"""Write Finder icon positions without launching Finder or requesting Automation."""
import sys
from pathlib import Path
from ds_store import DSStore

with DSStore.open(str(Path(sys.argv[1]) / ".DS_Store"), "w+") as store:
    store["."]["bwsp"] = {
        "WindowBounds": "{{180, 180}, {560, 320}}",
        "ShowToolbar": False, "ShowSidebar": False, "ShowStatusBar": False,
        "ShowPathbar": False, "ShowTabView": False,
    }
    store["."]["vSrn"] = ("long", 1)
    store["."]["icvp"] = {
        "viewOptionsVersion": 1, "arrangeBy": "none", "iconSize": 112.0,
        "textSize": 14.0, "showIconPreview": True, "labelOnBottom": True,
        "showItemInfo": False, "backgroundType": 0,
    }
    store["."]["vstl"] = ("type", b"icnv")
    store["Truffly.app"]["Iloc"] = (140, 145)
    store["Applications"]["Iloc"] = (410, 145)

with DSStore.open(str(Path(sys.argv[1]) / ".DS_Store"), "r") as store:
    if (store["."]["vstl"] != (b"type", b"icnv")
            or store["Truffly.app"]["Iloc"] != (140, 145)
            or store["Applications"]["Iloc"] != (410, 145)):
        raise ValueError("Unexpected Finder layout")
