"""Regenerate parser notices and Xcode scanner fallbacks from resolved Swift packages."""
import json
from pathlib import Path
import re
import subprocess
import sys

root = Path(__file__).resolve().parent.parent
checkouts = Path(sys.argv[1])
lock = root / 'ErhuX.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'
out = root / 'Sources/Review/Scanners'
(out / 'tree_sitter').mkdir(parents=True, exist_ok=True)
notices = []
for pin in json.loads(lock.read_text())['pins']:
    name = pin['identity']
    if not name.startswith('tree-sitter-') or name == 'tree-sitter-swift':
        continue
    repo = checkouts / name
    revision = subprocess.check_output(['git', '-C', repo, 'rev-parse', 'HEAD'], text=True).strip()
    if revision != pin['state']['revision']:
        raise ValueError(f'Unexpected revision of {name}')
    license_text = next(repo.glob('LICENSE*')).read_text()
    notices.append(f"{pin['location']} @ {revision}\n{license_text.strip()}\n")

    # These manifests conditionally include src/scanner.c using the working directory
    # of the manifest process. Xcode can omit it. Weak exports defer to SwiftPM if present.
    if name.removeprefix('tree-sitter-') not in ('css', 'cuda', 'javascript', 'lua', 'python', 'yaml'):
        continue
    source = (repo / 'src/scanner.c').read_text()
    source, count = re.subn(r'^(?=(?:bool|void|unsigned) \*?tree_sitter_\w+_external_scanner_)',
                            '__attribute__((weak)) ', source, flags=re.MULTILINE)
    if count != 5:
        raise ValueError(f'Unexpected scanner interface in {name}')
    if name == 'tree-sitter-yaml':
        source = source.replace('schema.x.c', 'schema.x.h')
        (out / 'schema.core.h').write_text((repo / 'src/schema.core.c').read_text())
    for header in re.findall(r'#include "(tree_sitter/\w+.h)"', source) + ['tree_sitter/alloc.h']:
        destination = out / header
        data = (repo / 'src' / header).read_bytes()
        if destination.exists() and destination.read_bytes() != data:
            raise ValueError(f'Check compatibility of {name} {header}')
        destination.write_bytes(data)
    (out / (name + '.c')).write_text(f'// From {name} @ {revision}. See Scripts/sync-review-grammars.py.\n' + source)
gitignore_license = (root / 'Packages/TreeSitterGitIgnore/LICENSE').read_text()
notices.append("https://github.com/shunsambongi/tree-sitter-gitignore @ f4685bf11ac466dd278449bcfe5fd014e94aa504\n"
               + gitignore_license.strip() + "\n")
(root / 'Resources/GrammarLicenses.txt').write_text('\n'.join(notices))
