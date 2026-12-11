# Render the hardened GDS to a PNG for the docs (klayout batch mode).
# Only the routing metals are drawn, on a dark background, so the placement
# and routing read at a glance; the six SRAM macros show as dense blocks.
#
#   klayout -z -r scripts/render_layout.py \
#     -rd gds=tt_submission/tt_um_dual.gds -rd out=docs/img/layout.png [-rd width=2400]
import pya

width = int(globals().get("width", "2400"))

# IHP SG13 GDS layer numbers (drawing datatype 0) and colors
LAYERS = [
    ("Metal2", 10, 0xd1495b),
    ("Metal3", 30, 0x2ec4b6),
    ("Metal4", 50, 0xedae49),
    ("TopMetal1", 126, 0x8d99ae),
]

view = pya.LayoutView()
view.set_config("background-color", "#0d1117")
view.set_config("grid-visible", "false")
view.set_config("text-visible", "false")
view.set_config("bitmap-oversampling", "2")
view.load_layout(gds, True)
view.clear_layers()
for name, num, col in LAYERS:
    lp = pya.LayerPropertiesNode()
    lp.source = f"{num}/0@1"
    lp.name = name
    lp.fill_color = col
    lp.frame_color = col
    lp.dither_pattern = 1 if name == "TopMetal1" else 0  # hollow / solid
    lp.transparent = False
    lp.width = 0
    view.insert_layer(view.end_layers(), lp)
view.max_hier()
view.zoom_fit()
box = view.active_cellview().cell.dbbox()
height = int(round(width * box.height() / box.width()))
view.save_image(out, width, height)
print("wrote", out, width, "x", height, "um:", box.width(), "x", box.height())
