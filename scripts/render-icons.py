"""Render Peek from packaging/icons using Python, Pillow, Cairo and GI Rsvg."""

from io import BytesIO
from pathlib import Path
from xml.etree import ElementTree

import cairo
import gi
from PIL import Image

gi.require_version('Rsvg', '2.0')
from gi.repository import Rsvg


root = Path(__file__).resolve().parents[1]
icons = root / 'packaging/icons'
frontend = root / 'frontend'
android = frontend / 'android/app/src/main/res'
sizes = [16, 20, 24, 28, 32, 36, 40, 48, 64, 96, 128, 256]


def render(svg, width=1024, height=1024):
    surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, width, height)
    viewport = Rsvg.Rectangle()
    viewport.width, viewport.height = width, height
    Rsvg.Handle.new_from_data(svg).render_document(cairo.Context(surface), viewport)
    output = BytesIO()
    surface.write_to_png(output)
    return Image.open(output).convert('RGBA')


def square(image, size):
    return image.resize((size, size), Image.Resampling.LANCZOS)


def windows(image, target):
    image.save(target, sizes=[(s, s) for s in sizes])


source = (icons / 'connective.svg').read_bytes()
app = render(source)
app.save(icons / 'connective-1024.png')
for size in (16, 32, 48, 64, 128, 256):
    square(app, size).save(icons / f'connective-{size}.png')
windows(app, frontend / 'windows/runner/resources/app_icon.ico')
square(app, 128).save(frontend / 'assets/peek.png')

# Keep the artwork wide. Native tray hosts expect a square canvas.
for name in ('tray', 'tray-connected'):
    wide = render((icons / f'{name}.svg').read_bytes(), 1024, 640)
    wide.resize((256, 160), Image.Resampling.LANCZOS).save(icons / f'{name}.png')
    canvas = Image.new('RGBA', (1024, 1024))
    canvas.paste(wide, (0, 192))
    windows(canvas, frontend / f'assets/{name}.ico')
    square(canvas, 64).save(frontend / f'assets/{name}.png')

# Android masks the central 72 dp of a 108 dp foreground. Extend the face
# into the overscan area and move the rays inside the circular launcher mask.
svg = ElementTree.fromstring(source)
svg.set('viewBox', '-64 -64 384 384')
layers = svg.find('{*}g')
del layers.attrib['clip-path']
layers.remove(layers[0])  # The launcher supplies the background.
layers[-1].set('d', 'M157 44L162 28M188 59L202 47M209 84L226 81')
foreground = render(ElementTree.tostring(svg))
for density, scale in zip(('mdpi', 'hdpi', 'xhdpi', 'xxhdpi', 'xxxhdpi'), (1, 1.5, 2, 3, 4)):
    square(app, int(48 * scale)).save(android / f'mipmap-{density}/ic_launcher.png')
    square(foreground, int(108 * scale)).save(android / f'drawable-{density}/ic_launcher_foreground.png')
