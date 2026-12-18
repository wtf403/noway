import base64
from pathlib import Path
print("NOWAY_BUNDLE:" + base64.b64encode(Path('/content/noway-cli/d81a2051-0039-4734-be08-770c8ac0c1ce/bundle.zip').read_bytes()).decode())
