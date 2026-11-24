# dmgbuild settings: Paper-style install window (drag Nument into Applications). Values come in via -D defines.
import os
app = defines['app']
readme = defines.get('readme')
here = defines['here']
format = 'UDZO'
filesystem = 'HFS+'
files = [app] + ([readme] if readme and os.path.exists(readme) else [])
symlinks = {'Applications': '/Applications'}
icon_locations = {'Nument.app': (170, 215), 'Applications': (490, 215)}
if readme and os.path.exists(readme):
    icon_locations[os.path.basename(readme)] = (330, 340)
background = os.path.join(here, 'background.tiff')
window_rect = ((200, 160), (660, 420))
default_view = 'icon-view'
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
icon_size = 96
text_size = 12
arrange_by = None
include_icon_view_settings = True
