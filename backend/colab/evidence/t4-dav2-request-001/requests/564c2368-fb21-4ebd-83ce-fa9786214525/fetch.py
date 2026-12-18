import base64
from pathlib import Path
print("NOWAY_BUNDLE:" + base64.b64encode(Path('/content/noway-cli/564c2368-fb21-4ebd-83ce-fa9786214525/bundle.zip').read_bytes()).decode())
