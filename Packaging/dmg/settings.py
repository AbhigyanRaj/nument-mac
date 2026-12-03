# dmgbuild settings: Paper-style install window (1 drag, 2 Terminal line, 3 open). Values come in via -D defines.
# Icon centres must match background.html (660x530).
import os
app = defines['app']
command = defines.get('command')
here = defines['here']
format = 'UDZO'
filesystem = 'HFS+'
files = [app] + ([command] if command and os.path.exists(command) else [])
symlinks = {'Applications': '/Applications'}
icon_locations = {'Nument.app': (230, 196), 'Applications': (430, 196)}
if command and os.path.exists(command):
    icon_locations[os.path.basename(command)] = (540, 326)
    hide_extensions = [os.path.basename(command)]
background = os.path.join(here, 'background.tiff')
window_rect = ((200, 140), (660, 562))  # 530 content + title bar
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
