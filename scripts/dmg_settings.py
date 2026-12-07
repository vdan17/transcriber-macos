# dmgbuild settings for the installer disk image (used by scripts/build_app.sh).
# dmgbuild writes the Finder window layout (.DS_Store) directly, without driving Finder.
# Paths come in through `dmgbuild -D name=value`: app, background, icon.
# The icon positions match the arrow drawn by scripts/make_dmg_background.swift.
import os

app = defines["app"]                    # path to Cheapukvitsa.app
app_name = os.path.basename(app)

# Volume
volume_name = "Cheapukvitsa"
format = "UDZO"                          # zlib-compressed read-only image
filesystem = "HFS+"
badge_icon = None
icon = defines["icon"]                   # volume icon (Resources/AppIcon.icns)

# Contents
files = [app]
symlinks = {"Applications": "/Applications"}

# Window: its size equals the background (660x400 points)
background = defines["background"]
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
sidebar_width = 0
window_rect = ((200, 120), (660, 400))
default_view = "icon-view"
include_icon_view_settings = True
include_list_view_settings = False

# Icons
icon_size = 128
text_size = 13
arrange_by = None
label_pos = "bottom"
icon_locations = {
    app_name: (170, 190),
    "Applications": (490, 190),
}
