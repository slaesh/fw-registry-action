# fw-registry-action

Reusable GitHub Composite Action to upload firmware binaries and release metadata to `fw-registry` (`POST /api/v1/releases/upload` & `/inspect`).

## Usage

```yaml
- name: Upload firmware to fw-registry
  uses: slaesh/fw-registry-action@v1
  with:
    file: .pio/build/release/firmware.bin
    device-class: inwall-relay
    hardware-revision: "1"
    version: ${{ steps.meta.outputs.ota_version }}
    channels: ${{ steps.meta.outputs.ota_channels }}
    release-url: ${{ steps.meta.outputs.release_url }}
    notes: ${{ steps.meta.outputs.release_notes }}
    token: ${{ secrets.OTA_TOKEN }}
```
