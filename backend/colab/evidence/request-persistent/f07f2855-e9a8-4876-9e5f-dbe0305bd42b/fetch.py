import base64
from pathlib import Path
print("NOWAY_BUNDLE:" + base64.b64encode(Path('/content/noway-cli/f07f2855-e9a8-4876-9e5f-dbe0305bd42b/bundle.zip').read_bytes()).decode())
