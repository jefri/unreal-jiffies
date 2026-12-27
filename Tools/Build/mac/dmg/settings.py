"""What the Mac disk image looks like, for dmgbuild. See dmg.sh."""
from pathlib import Path

app = defines["app"]  # noqa: F821, dmgbuild supplies it
art = Path(defines["art"])  # noqa: F821

format = "ULMO"  # LZMA, the smallest. Needs macOS 10.15, older than any Mac with Apple silicon.
files = [app]
symlinks = {"Applications": "/Applications"}
if defines.get("icon"):  # noqa: F821
    icon = defines["icon"]  # noqa: F821
elif (Path(app) / "Contents/Resources/AppIcon.icns").is_file():
    icon = f"{app}/Contents/Resources/AppIcon.icns"
if (art / "background.png").is_file():
    background = str(art / "background.png")

window_rect = ((240, 300), (720, 500))
default_view = "icon-view"
show_toolbar = show_status_bar = show_tab_view = show_pathbar = show_sidebar = False
icon_size = 112
text_size = 14
icon_locations = {Path(app).name: (202, 302), "Applications": (518, 302)}
# Do not set hide_extensions. It adds Finder data to the app, which breaks its signature.
