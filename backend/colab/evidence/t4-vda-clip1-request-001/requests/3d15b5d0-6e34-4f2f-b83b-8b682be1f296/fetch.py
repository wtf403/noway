import base64
from pathlib import Path
print("NOWAY_BUNDLE:" + base64.b64encode(Path('/content/noway-cli/3d15b5d0-6e34-4f2f-b83b-8b682be1f296/bundle.zip').read_bytes()).decode())
