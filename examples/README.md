# Examples

`images/` contains two small input images for checking the single-image UDP
workflow. From the repository root:

```powershell
python tools\send_image.py examples\images\00001.jpg `
  --bind-ip 192.168.1.102 `
  --timeout 20
```
