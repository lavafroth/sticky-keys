const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const config = @import("config.zig");

/// ioctl command to exclusively grab a device
pub const EVIOCGRAB = linux.IOCTL.IOW('E', 0x90, c_int);
pub const EVIOCSCLOCKID = linux.IOCTL.IOW('E', 0xa0, c_int);
pub const CLOCK_MONOTONIC = 1;
pub const EV_SYN = 0x00;
pub const EV_KEY = 0x01;
pub const ABS_X = 0x00;
pub const ABS_Y = 0x01;
pub const EV_ABS = 0x03;
pub const SYN_REPORT = 0x00;
pub const KEY_MAX = 0x2ff;
pub const KEY_CNT = KEY_MAX + 1;
pub const KEY_LEFTCTRL = 29;
pub const KEY_RIGHTCTRL = 97;
pub const KEY_LEFTSHIFT = 42;
pub const KEY_RIGHTSHIFT = 54;
pub const KEY_LEFTMETA = 125;
pub const KEY_RIGHTMETA = 126;
pub const KEY_LEFTALT = 56;
pub const KEY_RIGHTALT = 100;
pub const EV_LED = 0x11;
pub const LED_CAPSL = 0x01;
pub const BTN_LEFT = 0x110;
pub const BTN_RIGHT = 0x111;
pub const BTN_TOOL_FINGER = 0x145;
pub const BTN_TOUCH = 0x14a;

const MODIFIERS = [_]u16{ KEY_LEFTCTRL, KEY_RIGHTCTRL, KEY_LEFTSHIFT, KEY_RIGHTSHIFT, KEY_LEFTMETA, KEY_RIGHTMETA, KEY_LEFTALT, KEY_RIGHTALT };

const TIMEOUT_MARKER = std.mem.readInt(u64, "TIMEOUT\x00", .big);

pub const UInputSetup = extern struct {
    bustype: u16,
    vendor: u16,
    product: u16,
    version: u16,
    name: [80]u8,
    ff_effects_max: u32 = 0,
};

const UINPUT_IOCTL_BASE = 'U';
pub const UI_SET_EVBIT = linux.IOCTL.IOW(UINPUT_IOCTL_BASE, 100, c_int);
pub const UI_SET_KEYBIT = linux.IOCTL.IOW(UINPUT_IOCTL_BASE, 101, c_int);
pub const UI_DEV_CREATE = linux.IOCTL.IO(UINPUT_IOCTL_BASE, 1);
pub const UI_DEV_DESTROY = linux.IOCTL.IO(UINPUT_IOCTL_BASE, 2);
pub const UI_DEV_SETUP = linux.IOCTL.IOW(UINPUT_IOCTL_BASE, 3, UInputSetup);

const InputEvent = extern struct {
    time_sec: linux.time_t,
    time_usec: linux.time_t,
    type: u16,
    code: u16,
    value: i32,
    fn timeMilliseconds(self: *InputEvent) i64 {
        return self.time_sec * 1000 + @divTrunc(self.time_usec, 1000);
    }
};

const DeviceContext = struct {
    file: std.Io.File,
    writer: *std.Io.Writer,
    path: []u8,
    input_event: InputEvent,
    fn setCapsLockLED(self: *DeviceContext, value: i32) !void {
        try self.writer.writeAll(@ptrCast(&InputEvent{
            .type = EV_LED,
            .code = LED_CAPSL,
            .value = value,
            .time_sec = 0,
            .time_usec = 0,
        }));
    }
    fn sync(self: *DeviceContext) !void {
        try self.writer.writeAll(@ptrCast(&std.mem.zeroes(InputEvent)));
        return self.writer.flush();
    }
};

const VirtualDevice = struct {
    file: std.Io.File,
    writer: *std.Io.Writer,

    fn dispatch(self: *VirtualDevice, transaction: []const u8) !void {
        try self.writer.writeAll(transaction);
    }

    fn sendEvent(self: *VirtualDevice, typ: u16, code: u16, value: i32) !void {
        return self.dispatch(@ptrCast(&InputEvent{ .code = code, .type = typ, .value = value, .time_sec = 0, .time_usec = 0 }));
    }

    fn sync(self: *VirtualDevice) !void {
        try self.sendEvent(EV_SYN, SYN_REPORT, 0);
        return self.writer.flush();
    }

    fn sendKey(self: *VirtualDevice, code: u16, value: i32) !void {
        return self.sendEvent(EV_KEY, code, value);
    }
};

const ModifierState = enum(u8) {
    Free,
    Latched,
    Locked,
    fn value(self: ModifierState) i32 {
        if (self == .Free) return 0;
        return 1;
    }
};
const ModifierTransition = [3]ModifierState{ .Latched, .Free, .Free };
const Modifier = struct { last: linux.time_t, state: ModifierState };

const Point2D = struct {
    x: i64,
    y: i64,
};

const TouchStage = enum(u8) {
    NotedXY = 0,
    Initialized,
    NotedX,
};

const Touch = struct {
    began: Point2D,
    ended: Point2D,
    last_ms: i64,
    stage: TouchStage,
    active_timer_id: u8,
};

const Handler = struct {
    modifiers: [8]Modifier,
    keyboard: *DeviceContext,
    virtual_device: *VirtualDevice,
    touch: Touch,
    config: *const config.Config,

    fn unlatch(self: *Handler) void {
        for (0..self.modifiers.len) |i| {
            if (self.modifiers[i].state == .Latched) {
                self.modifiers[i].state = .Free;
                self.modifiers[i].last = 0;
            }
        }
    }

    fn commit(self: *Handler) !void {
        for (0..self.modifiers.len) |i| {
            try self.virtual_device.sendKey(MODIFIERS[i], self.modifiers[i].state.value());
        }
        try self.virtual_device.sync();
        try self.keyboard.setCapsLockLED(self.indicator());
        try self.keyboard.sync();
    }

    fn indicator(self: *Handler) i32 {
        for (self.modifiers) |m| {
            if (m.state != .Free) return 1;
        }
        return 0;
    }

    fn anyLatched(self: *Handler) bool {
        for (self.modifiers) |m| {
            if (m.state == .Latched) return true;
        }
        return false;
    }

    fn modifierPressed(self: *Handler, modifier_index: usize, event_time_ms: linux.time_t) void {
        const modifier = &self.modifiers[modifier_index];
        const elapsed_ms = event_time_ms - modifier.last;

        var new_state = ModifierState.Locked;

        if (elapsed_ms > self.config.double_tap)
            new_state = ModifierTransition[@backingInt(modifier.state)];

        if (modifier.state != new_state) modifier.state = new_state;

        modifier.last = event_time_ms;
    }

    fn tapEuclideanDistanceSquare(self: *Handler) i64 {
        const dx = self.touch.ended.x - self.touch.began.x;
        const dy = self.touch.ended.y - self.touch.began.y;
        return dx * dx + dy * dy;
    }
};

const input_device_max_size = "/dev/input/event".len + 8;
const read_buffer_size = 4096;
const line_buffer_size = 256;

const DeviceDetectionError = error{NoKeyboardFound};
const RuntimeError = error{DeviceDisconnected};
const DebugError = error{EscapeHatch};

/// Greedily fills the pb buffer with the name of the first
/// `kbd` handler device having the word "keyboard" in the name.
/// Returns the length of the path.
pub fn detectDevice(pb: *[input_device_max_size]u8, category: DeviceCategory, io: Io) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io, "/proc/bus/input/devices", .{ .mode = .read_only });
    defer file.close(io);
    return parseInputProcFile(file, pb, category, io);
}

const DeviceCategory = enum(u8) { Keyboard, Touchpad };

pub fn parseInputProcFile(file: Io.File, pb: *[input_device_max_size]u8, category: DeviceCategory, io: Io) ![]u8 {
    var read_buffer: [read_buffer_size]u8 = undefined;
    var fr = file.reader(io, &read_buffer);
    var reader = &fr.interface;

    var line_buffer: [line_buffer_size]u8 = undefined;
    var line = std.Io.Writer.fixed(&line_buffer);
    var name_has_keyboard = false;

    const name_prefix = "N: Name=";
    const handler_prefix = "H: Handlers=";

    while (true) : (line.end = 0) {
        const consumed = reader.streamDelimiter(&line, '\n') catch |err| {
            if (err == error.EndOfStream) break else return err;
        };
        _ = reader.toss(1);
        if (consumed == 0) {
            name_has_keyboard = false;
        }

        const line_contents = line.buffer[0..line.end];

        var name_pattern: []const u8 = @ptrCast("keyboard");
        var type_pattern: []const u8 = @ptrCast("kbd");

        switch (category) {
            .Keyboard => {},
            .Touchpad => {
                name_pattern = "touchpad";
                type_pattern = "mouse";
            },
        }

        if (std.mem.startsWith(u8, line_contents, name_prefix)) {
            name_has_keyboard = std.ascii.findIgnoreCasePos(line_contents, name_prefix.len, name_pattern) != null;
            continue;
        }
        if (name_has_keyboard and std.mem.startsWith(u8, line_contents, handler_prefix)) {
            _ = std.mem.findPos(u8, line_contents, handler_prefix.len, type_pattern) orelse continue;
            const began = std.mem.findPos(u8, line_contents, handler_prefix.len, "event") orelse continue;
            const ended = std.mem.findScalarPos(u8, line_contents, began, ' ') orelse line.end;

            const written = try std.fmt.bufPrint(pb, "/dev/input/{s}", .{line_contents[began..ended]});
            return written; // referencing data owned by main
        }
    }
    return DeviceDetectionError.NoKeyboardFound;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var args_iter = init.minimal.args.iterate();
    _ = args_iter.next(); // skip program name
    const config_path = args_iter.next();
    const config_opts = if (config_path != null) try config.parseConfig(config_path.?, io) else config.default;

    var keyboard_pb: [input_device_max_size]u8 = undefined;
    var touchpad_pb: [input_device_max_size]u8 = undefined;

    // *_pb pathbufs must live as long as device
    var keyboard = DeviceContext{
        .input_event = undefined,
        .path = try detectDevice(&keyboard_pb, .Keyboard, io),
        .file = undefined,
        .writer = undefined,
    };

    keyboard.file = std.Io.Dir.openFileAbsolute(io, keyboard.path, .{ .mode = .read_write, .lock_nonblocking = true }) catch |err| {
        std.log.err("failed to open keyboard device: {s}", .{keyboard.path});
        return err;
    };
    defer keyboard.file.close(io);
    var keyboard_buffer: [@sizeOf(InputEvent) * 2]u8 = undefined;
    var keyboard_writer = keyboard.file.writer(io, &keyboard_buffer);
    keyboard.writer = &keyboard_writer.interface;

    var touchpad = DeviceContext{
        .input_event = undefined,
        .path = try detectDevice(&touchpad_pb, .Touchpad, io),
        .file = undefined,
        .writer = undefined, // can stay undefined as we don't write to the touchpad
    };

    touchpad.file = std.Io.Dir.openFileAbsolute(io, touchpad.path, .{ .mode = .read_only, .lock_nonblocking = true }) catch |err| {
        std.log.err("failed to open touchpad device: {s}", .{touchpad.path});
        return err;
    };
    defer touchpad.file.close(io);

    try io.sleep(.fromSeconds(1), .awake);

    _ = linux.ioctl(keyboard.file.handle, EVIOCSCLOCKID, CLOCK_MONOTONIC);
    _ = linux.ioctl(keyboard.file.handle, EVIOCGRAB, 1);
    defer _ = linux.ioctl(keyboard.file.handle, EVIOCGRAB, 0);

    _ = linux.ioctl(touchpad.file.handle, EVIOCSCLOCKID, CLOCK_MONOTONIC);

    try io.sleep(.fromSeconds(1), .awake);

    var virtual_device = VirtualDevice{ .file = undefined, .writer = undefined };
    virtual_device.file = std.Io.Dir.openFileAbsolute(io, "/dev/uinput", .{ .mode = .write_only, .lock_nonblocking = true }) catch |err| {
        std.log.err("failed to open uinput to create virtual device", .{});
        return err;
    };

    defer virtual_device.file.close(io);

    var virtual_device_buffer: [16 * @sizeOf(InputEvent)]u8 = undefined;
    var virtual_device_writer = virtual_device.file.writerStreaming(io, &virtual_device_buffer);
    virtual_device.writer = &virtual_device_writer.interface;

    _ = linux.ioctl(virtual_device.file.handle, UI_SET_EVBIT, EV_KEY);
    for (0..KEY_CNT) |i| {
        _ = linux.ioctl(virtual_device.file.handle, UI_SET_KEYBIT, i);
    }

    var setup = std.mem.zeroes(UInputSetup);
    setup.vendor = 0xbabe;
    setup.product = 0x1337;
    setup.version = 0x0001;
    const name = "sticky keys";
    for (name, 0..) |v, i| {
        setup.name[i] = v;
    }

    _ = linux.ioctl(virtual_device.file.handle, UI_DEV_SETUP, @intFromPtr(&setup));
    _ = linux.ioctl(virtual_device.file.handle, UI_DEV_CREATE, 0);

    defer _ = linux.ioctl(virtual_device.file.handle, UI_DEV_DESTROY, 0);

    var ring = try linux.IoUring.init(16, 0);
    defer ring.deinit();

    std.log.info("latched to keyboard {s}\n", .{keyboard.path});

    _ = try ring.read(@intFromPtr(&keyboard), keyboard.file.handle, .{ .buffer = @ptrCast(&keyboard.input_event) }, 0);
    _ = try ring.read(@intFromPtr(&touchpad), touchpad.file.handle, .{ .buffer = @ptrCast(&touchpad.input_event) }, 0);

    var machine: Handler = .{
        .keyboard = &keyboard,
        .virtual_device = &virtual_device,
        .modifiers = std.mem.zeroes([8]Modifier),
        .config = &config_opts,
        .touch = std.mem.zeroes(Touch),
    };

    const timer: linux.kernel_timespec = .{
        .sec = 0,
        .nsec = config_opts.touch_timeout * 1000 * 1000,
    };

    while (true) {
        _ = ring.submit_and_wait(1) catch |err| {
            if (err == error.SignalInterrupt) continue;
            return err;
        };
        try consumeAndRequeue(&ring, &machine, &timer);
    }
}

fn consumeAndRequeue(ring: *linux.IoUring, machine: *Handler, timer: *const linux.kernel_timespec) !void {
    const head = ring.cq.head.* & ring.cq.mask;
    const cqe = ring.cq.cqes[head];
    defer ring.cq_advance(1);

    if (cqe.user_data & TIMEOUT_MARKER == TIMEOUT_MARKER and linux.errno(cqe.res) == .TIME) {
        if (cqe.user_data & 0xff != machine.touch.active_timer_id) return;
        machine.unlatch();
        try machine.commit();
        return;
    }

    if (linux.errno(cqe.res) == .NODEV) {
        return RuntimeError.DeviceDisconnected;
    }

    // cater to whichever device sends an event
    const device_context_ptr = cqe.user_data;
    const device_context: *DeviceContext = @ptrFromInt(device_context_ptr);

    if (cqe.res != @sizeOf(InputEvent)) {
        std.log.warn("got incomplete input event data from device: {d} bytes instead of 24\n", .{cqe.res});
    } else {
        const triggerTimer = try handleEvent(machine, device_context);
        if (triggerTimer) _ = try ring.timeout(TIMEOUT_MARKER | machine.touch.active_timer_id, timer, 0, 0);
    }
    _ = try ring.read(cqe.user_data, device_context.file.handle, .{ .buffer = @ptrCast(&device_context.input_event) }, 0);
}

fn handleEvent(machine: *Handler, device_context: *DeviceContext) !bool {
    const code = device_context.input_event.code;
    const value = device_context.input_event.value;

    const is_key = device_context.input_event.type == EV_KEY;
    const is_coordinate = device_context.input_event.type == EV_ABS;
    const is_pressed = value == 1;
    const click_not_touch = is_key and (code == BTN_LEFT or code == BTN_RIGHT or code == BTN_TOOL_FINGER);
    const click_is_touch = is_key and code == BTN_TOUCH;
    const key_not_click = is_key and !(click_is_touch or click_not_touch);
    const touch_pressed = click_is_touch and is_pressed;
    const second_tap_in_time = touch_pressed and device_context.input_event.timeMilliseconds() < machine.touch.last_ms + machine.config.touch_timeout;
    const touch_released = click_is_touch and value == 0;
    const x_axis = is_coordinate and code == ABS_X;
    const y_axis = is_coordinate and code == ABS_Y;
    const threshold: i64 = machine.config.touch_grace_area;
    const released_inside_circle = touch_released and machine.tapEuclideanDistanceSquare() < threshold * threshold;
    const released_beyond_circle = touch_released and !released_inside_circle;
    const trigger_timer = released_inside_circle and machine.anyLatched();
    const modifier_index = if (key_not_click) std.mem.findScalar(u16, &MODIFIERS, device_context.input_event.code) else null;
    const passthrough_modifier = modifier_index != null and !machine.config.modifiers_enabled[modifier_index.?];
    const catchall_key = key_not_click and modifier_index == null;
    const modifier_key_pressed = modifier_index != null and is_pressed and !passthrough_modifier;

    if (touch_released) machine.touch.last_ms = device_context.input_event.timeMilliseconds();
    if (trigger_timer) return true;
    if (second_tap_in_time) machine.touch.active_timer_id +%= 1;

    if (touch_pressed) machine.touch.stage = .Initialized;

    if (released_beyond_circle) {
        machine.unlatch();
        try machine.commit();
    }

    if (catchall_key) {
        try machine.virtual_device.dispatch(@ptrCast(&device_context.input_event));
        try machine.virtual_device.sync();
        machine.unlatch();
        try machine.commit();
    }

    if (passthrough_modifier) {
        if (value == 0) {
            machine.modifiers[modifier_index.?].state = .Free;
        } else {
            machine.modifiers[modifier_index.?].state = .Locked;
        }
        try machine.virtual_device.dispatch(@ptrCast(&device_context.input_event));
        try machine.virtual_device.sync();
        try machine.commit();
    }

    if (modifier_key_pressed) {
        machine.modifierPressed(modifier_index.?, device_context.input_event.timeMilliseconds());
        try machine.commit();
    }

    // the kernel sends x and y values in separate events:
    // first note x value, then y
    if (x_axis and machine.touch.stage == .Initialized) {
        machine.touch.began.x = value;
        machine.touch.stage = .NotedX;
    }

    if (y_axis and machine.touch.stage == .NotedX) {
        machine.touch.began.y = value;
        machine.touch.stage = .NotedXY;
    }

    if (x_axis) machine.touch.ended.x = value;
    if (y_axis) machine.touch.ended.y = value;

    return false;
}

test "test sample devices proc file" {
    const io = std.testing.io;
    var file = try std.Io.Dir.cwd().openFile(io, "tests/procfile", .{ .mode = .read_only });
    defer file.close(io);
    var pb: [input_device_max_size]u8 = undefined;
    const name = try parseInputProcFile(file, &pb, .Keyboard, io);
    const is_event0 = std.mem.eql(u8, name, "/dev/input/event0");
    try std.testing.expect(is_event0);
}

test "test handler latch unlatch then lock" {
    var machine: Handler = .{
        .config = &config.default,
        .keyboard = undefined,
        .virtual_device = undefined,
        .modifiers = std.mem.zeroes([8]Modifier),
        .touch = std.mem.zeroes(Touch),
    };

    const began_ms = 400;
    var now: i64 = began_ms;
    machine.modifierPressed(0, now);
    try std.testing.expect(machine.modifiers[0].state == .Latched);
    try std.testing.expect(machine.modifiers[0].last == now);

    now += 300;

    machine.modifierPressed(0, now);
    try std.testing.expect(machine.modifiers[0].state == .Free);
    try std.testing.expect(machine.modifiers[0].last == now);

    now += 400;

    machine.modifierPressed(0, now);
    try std.testing.expect(machine.modifiers[0].state == .Latched);
    try std.testing.expect(machine.modifiers[0].last == now);

    now += 100;

    machine.modifierPressed(0, now);
    try std.testing.expect(machine.modifiers[0].state == .Locked);
    try std.testing.expect(machine.modifiers[0].last == now);
}

test "test handler lock" {
    var machine: Handler = .{
        .config = &config.default,
        .keyboard = undefined,
        .virtual_device = undefined,
        .modifiers = std.mem.zeroes([8]Modifier),
        .touch = std.mem.zeroes(Touch),
    };

    const began_ms = 400;
    var now: i64 = began_ms;
    machine.modifierPressed(0, now);
    try std.testing.expect(machine.modifiers[0].state == .Latched);
    try std.testing.expect(machine.modifiers[0].last == now);

    now += 100;

    machine.modifierPressed(0, now);
    try std.testing.expect(machine.modifiers[0].state == .Locked);
    try std.testing.expect(machine.modifiers[0].last == now);
}

test "test latch-release quick succession yields no lock" {
    var machine: Handler = .{
        .config = &config.default,
        .keyboard = undefined,
        .virtual_device = undefined,
        .modifiers = std.mem.zeroes([8]Modifier),
        .touch = std.mem.zeroes(Touch),
    };

    const began_ms = 400;
    var now: i64 = began_ms;
    machine.modifierPressed(0, now);
    try std.testing.expect(machine.modifiers[0].state == .Latched);
    try std.testing.expect(machine.modifiers[0].last == now);

    // one millsecond later a key unlatches the modifier
    now += 1;
    machine.unlatch();
    try std.testing.expect(machine.modifiers[0].state == .Free);
    try std.testing.expect(machine.modifiers[0].last == 0);

    // another millsecond later relatch
    now += 1;
    machine.modifierPressed(0, now);
    try std.testing.expect(machine.modifiers[0].state == .Latched);
    try std.testing.expect(machine.modifiers[0].last == now);

    // one millsecond later, another key unlatches the modifier
    now += 1;
    machine.unlatch();
    try std.testing.expect(machine.modifiers[0].state == .Free);
    try std.testing.expect(machine.modifiers[0].last == 0);
}
