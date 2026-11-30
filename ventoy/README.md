# Ventoy layout

Copy this directory's contents to the root of the Ventoy data partition:

```bash
sudo mkdir -p /run/media/$USER/Ventoy/isos
sudo cp -a ventoy/. /run/media/$USER/Ventoy/
sudo cp output/arch-unified.iso output/arch-unified.iso.sha256 /run/media/$USER/Ventoy/isos/
sync
```

Result on the stick:

```text
/ventoy/ventoy.json
/isos/arch-unified.iso
/isos/arch-unified.iso.sha256
```

`ventoy.json` defaults to the ISO in `/isos`, uses list mode, a 10 s
timeout, and hides dot/underscore files and macOS metadata. It uses
Ventoy's default menu theme.

Adjust `VTOY_DEFAULT_IMAGE` and the `menu_alias` image path if the ISO
name changes.
