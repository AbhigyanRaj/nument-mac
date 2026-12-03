# dmgbuild settings: Paper-style install window (1 drag, 2 Terminal line, 3 open). Values come in via -D defines.
# Icon centres must match background.html (660x520).
import os
app = defines['app']
here = defines['here']
format = 'UDZO'
filesystem = 'HFS+'
files = [app]
symlinks = {'Applications': '/Applications'}
icon_locations = {'Nument.app': (230, 196), 'Applications': (430, 196)}
background = os.path.join(here, 'background.tiff')
window_rect = ((200, 140), (660, 552))  # 520 content + title bar
default_view = 'icon-view'
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
icon_size = 72
text_size = 12
arrange_by = None
include_icon_view_settings = True
