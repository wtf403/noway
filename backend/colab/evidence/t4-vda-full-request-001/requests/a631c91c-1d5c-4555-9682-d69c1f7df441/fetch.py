import base64
from pathlib import Path
print("NOWAY_BUNDLE:" + base64.b64encode(Path('/content/noway-cli/a631c91c-1d5c-4555-9682-d69c1f7df441/bundle.zip').read_bytes()).decode())
