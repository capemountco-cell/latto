"""Renders the Latto app icon (boxed wordmark over an aurora glow) for iOS and macOS."""
import json, os, sys
from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FONT = next(p for p in ["/usr/share/fonts/opentype/inter/InterDisplay-Black.otf",
                        "/usr/share/fonts/opentype/inter/Inter-Black.otf",
                        "/usr/share/fonts/opentype/inter/Inter-ExtraBold.otf"] if os.path.exists(p))

def render(size=1024, rounded=False):
    s = size
    img = Image.new("RGB", (s, s), (0, 0, 0))
    glow = Image.new("RGB", (s, s), (0, 0, 0))
    d = ImageDraw.Draw(glow)
    for (cx, cy, r, col) in [(0.30, 0.22, 0.42, (0x5D, 0xA2, 0xFF)), (0.80, 0.62, 0.36, (0xE4, 0x93, 0xF6)), (0.22, 0.92, 0.30, (0x00, 0xDF, 0xE8))]:
        d.ellipse([(cx - r) * s, (cy - r) * s, (cx + r) * s, (cy + r) * s], fill=col)
    glow = glow.filter(ImageFilter.GaussianBlur(s * 0.16))
    img = Image.blend(img, glow, 0.55)
    # Box + wordmark
    font = ImageFont.truetype(FONT, int(s * 0.17))
    text = "LATTO"
    bbox = font.getbbox(text)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    padx, pady = s * 0.05, s * 0.035
    bw, bh = tw + 2 * padx, th + 2 * pady
    x0, y0 = (s - bw) / 2, (s - bh) / 2
    dr = ImageDraw.Draw(img)
    dr.rectangle([x0, y0, x0 + bw, y0 + bh], fill=(255, 255, 255))
    dr.text((x0 + padx - bbox[0], y0 + pady - bbox[1]), text, font=font, fill=(0, 0, 0))
    if rounded:
        # macOS icons carry their own rounded-square silhouette with margin.
        canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))
        inset = int(s * 0.1)
        inner = img.resize((s - 2 * inset, s - 2 * inset), Image.LANCZOS)
        mask = Image.new("L", inner.size, 0)
        ImageDraw.Draw(mask).rounded_rectangle([0, 0, inner.size[0] - 1, inner.size[1] - 1], radius=int(inner.size[0] * 0.225), fill=255)
        canvas.paste(inner, (inset, inset), mask)
        return canvas
    return img

def write_ios():
    d = os.path.join(ROOT, "App/iOS/Resources/Assets.xcassets/AppIcon.appiconset")
    os.makedirs(d, exist_ok=True)
    render().save(os.path.join(d, "icon-1024.png"))
    json.dump({"images": [{"filename": "icon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
               "info": {"author": "xcode", "version": 1}}, open(os.path.join(d, "Contents.json"), "w"), indent=2)

def write_mac():
    d = os.path.join(ROOT, "App/macOS/Resources/Assets.xcassets/AppIcon.appiconset")
    os.makedirs(d, exist_ok=True)
    base = render(1024, rounded=True)
    images = []
    for pt in [16, 32, 128, 256, 512]:
        for scale in [1, 2]:
            px = pt * scale
            name = f"icon_{pt}x{pt}{'@2x' if scale == 2 else ''}.png"
            base.resize((px, px), Image.LANCZOS).save(os.path.join(d, name))
            images.append({"filename": name, "idiom": "mac", "scale": f"{scale}x", "size": f"{pt}x{pt}"})
    json.dump({"images": images, "info": {"author": "xcode", "version": 1}}, open(os.path.join(d, "Contents.json"), "w"), indent=2)

def write_catalog_roots():
    for plat in ["iOS", "macOS"]:
        root = os.path.join(ROOT, f"App/{plat}/Resources/Assets.xcassets")
        json.dump({"info": {"author": "xcode", "version": 1}}, open(os.path.join(root, "Contents.json"), "w"), indent=2)
        c = os.path.join(root, "LaunchBackground.colorset")
        os.makedirs(c, exist_ok=True)
        json.dump({"colors": [{"color": {"color-space": "srgb", "components": {"red": "0.000", "green": "0.000", "blue": "0.000", "alpha": "1.000"}}, "idiom": "universal"}],
                   "info": {"author": "xcode", "version": 1}}, open(os.path.join(c, "Contents.json"), "w"), indent=2)

if __name__ == "__main__":
    write_ios(); write_mac(); write_catalog_roots()
    print("icons written")
