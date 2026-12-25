"""Arranges the window people see when they open the disk image: SwiftTorrent on the left, an arrow, and
the Applications folder on the right. It writes the settings Finder keeps in .DS_Store, so it works
without Finder, such as on GitHub's Macs.

Usage: layout.py <mounted volume>
"""
import os
import sys

from ds_store import DSStore
from mac_alias import Alias, Bookmark

volume = sys.argv[1]
background = os.path.join(volume, ".background.tiff")
# The same as in draw-background.swift. The title bar is part of the window's height.
width, height, title_bar = 640, 400, 32

with DSStore.open(os.path.join(volume, ".DS_Store"), "w+") as store:
    store["."]["vSrn"] = ("long", 1)
    store["."]["icvl"] = ("type", b"icnv")
    store["."]["bwsp"] = {
        "WindowBounds": f"{{{{320, 260}}, {{{width}, {height + title_bar}}}}}",
        "ContainerShowSidebar": False,
        "ShowPathbar": False,
        "ShowSidebar": False,
        "ShowStatusBar": False,
        "ShowTabView": False,
        "ShowToolbar": False,
        "SidebarWidth": 0,
    }
    store["."]["icvp"] = {
        "viewOptionsVersion": 1,
        "backgroundType": 2,
        "backgroundImageAlias": Alias.for_file(background).to_bytes(),
        "backgroundColorRed": 1.0,
        "backgroundColorGreen": 1.0,
        "backgroundColorBlue": 1.0,
        "arrangeBy": "none",
        "gridOffsetX": 0.0,
        "gridOffsetY": 0.0,
        "gridSpacing": 100.0,
        "iconSize": 128.0,
        "textSize": 13.0,
        "labelOnBottom": True,
        "showIconPreview": True,
        "showItemInfo": False,
        "scrollPositionX": 0.0,
        "scrollPositionY": 0.0,
    }
    store["."]["pBBk"] = Bookmark.for_file(background)
    store["SwiftTorrent.app"]["Iloc"] = (170, 190)
    store["Applications"]["Iloc"] = (470, 190)
