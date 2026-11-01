# Sticky Keys

An experimental fully statically compiled Linux sticky keys tool.

Built with zig 0.17.0

## Installation

```sh
zig build --release=fast
sudo install -o root -g root ./zig-out/bin/sticky-keys /usr/local/bin/sticky-keys
sudo install -o root -g root ./systemd/sticky-keys.service /etc/systemd/system/sticky-keys.service
systemctl enable --now sticky-keys.service
```

## Testing

```sh
zig test ./src/main.zig
```
