"""Run from the project root with PyYAML, tree-sitter-language-pack and Git Bash."""
import json
from pathlib import Path
import plistlib
import re
import subprocess

from tree_sitter_language_pack import get_parser
import yaml


def check_syntax(node, file):
    if node.is_missing or node.is_error:
        raise SyntaxError(f"{file} {node.start_point}: {node.type} {node.text[:100]!r}")
    for child in node.children:
        if child.has_error:
            check_syntax(child, file)


parser = get_parser('swift')
files = list(Path('.').glob('*/*.swift'))
for file in files:
    root = parser.parse(file.read_bytes()).root_node
    if root.has_error:
        check_syntax(root, file)
        raise SyntaxError(file)
print('PASS Swift syntax (tree-sitter)', len(files))

for file in Path('App').rglob('*.json'):
    json.loads(file.read_bytes())
target = yaml.safe_load(Path('project.yml').read_bytes())['targets']['LumenRaw']
settings = target['settings']['base']
sources = {s if isinstance(s, str) else s['path'] for s in target['sources']}
assert sources == {'Camera', 'Diagnostics', 'Export', 'UI', 'Motion', 'Metal', 'App', 'Processing'}
plist = plistlib.loads(Path('App/Info.plist').read_bytes())
assert plist['CFBundleVersion'] == settings['CURRENT_PROJECT_VERSION']
assert plist['CFBundleShortVersionString'] == settings['MARKETING_VERSION']
assert settings['MTL_FAST_MATH'] is False and settings['MTL_MATH_MODE'] == 'safe'
for flag in ['-Werror', '-fno-fast-math']:
    assert flag in settings['MTL_COMPILER_FLAGS'] and flag in settings['OTHER_CFLAGS']
assert plist['LSSupportsOpeningDocumentsInPlace'] and plist['UIFileSharingEnabled']
for key in ['SWIFT', 'GCC', 'MTL']:
    assert settings[key+'_TREAT_WARNINGS_AS_ERRORS'] is True
assert settings['SWIFT_STRICT_CONCURRENCY'] == 'complete' and settings['SWIFT_VERSION'] == '6.0'
ci = yaml.safe_load(Path('codemagic.yaml').read_bytes())['workflows']['lumenraw-unsigned-ipa']
for key in ['CFBundleVersion', 'CFBundleShortVersionString']:
    assert f'{key} raw "$app/Info.plist")" == {plist[key]} ]]' in ci['scripts'][-1]['script']
    print(key, plist[key])
bash = Path(r'C:\Program Files\Git\bin\bash.exe')
for script in ci['scripts'] + [{'script': Path('Tests/run.sh').read_text(encoding='utf8')}]:
    subprocess.run([bash if bash.exists() else 'bash', '-n'], input=script['script'].encode(), check=True)
print('PASS versions, plist, sources, compiler flags, YAML, Bash syntax and asset JSON')

swift = '\n'.join(f.read_text(encoding='utf8') for f in files if f.parent.name in sources)
assert swift.count('makeComputePipelineState(') == 1
cache = Path('Metal/PipelineCache.swift').read_text(encoding='utf8')
names = []
for file in Path('Metal').glob('*.metal'):
    code = file.read_text(encoding='utf8')
    names += re.findall(r'kernel void (\w+)', code)
    for texture in set(re.findall(r'(\w+)\.sample\(', code)):
        assert file.name == 'Viewfinder.metal' and f'texture2d<half> {texture} ' in code
for name in names:
    assert '"'+name+'"' in cache, name
    assert '"'+name+'"' in swift.replace(cache,''), name
shader = Path('Metal/LongExpShaders.metal').read_text(encoding='utf8')
assert shader.count('luma [[texture(4)]]') == shader.count('chroma [[texture(10)]]') == 2
assert shader.count('array<FRead,LR_VIDEO_BATCH_SIZE>') == 4
assert 'sizeof(WarpState)==112' in shader and 'static let warpBytes = 112' in swift
scratch = re.findall(r'threadgroup float \w+\[(\d+)\]', shader)
assert scratch and sum(map(int, scratch))*4 <= 32768
assert 'bulb_video' not in shader+swift
assert 'uvTile' not in shader and 'iclk_terms' in shader and 'iclk_quality' in shader
for name, terms in [('iclk_terms', ['rows','state','params','terms']), ('iclk',['terms','state','params']),
                    ('iclk_quality',['rows','state','smear'])]:
    signature = shader.split('kernel void '+name+'(')[1].split(') {')[0]
    for i,term in enumerate(terms):
        assert f'{term} [[buffer({i})]]' in signature
    assert f'encode(cmd,"{name}"' in swift
assert 'buffer(LongSettings.registrationTermsBytes)' in swift and 'offset: base,index: 1' in swift
assert '128*46*MemoryLayout<Float>.stride' in swift
assert 'terms+(k/32u)*46u' in shader and 'state.threadExecutionWidth == 32' in cache
assert 'guard !pyr.isEmpty' in swift and 'terms: opt.tripod ? nil' in swift
assert 'if !opt.raw && !opt.tripod && !opt.calibration' in swift
assert 'if !options.tripod && !options.calibration' in swift
assert 'Double(size) * period' in swift and 'thermal-degraded' in swift
assert settings['CURRENT_PROJECT_VERSION']=='17' and settings['MARKETING_VERSION']=='2.0.2'
assert 'state.staticThreadgroupMemoryLength <= 32768' in cache
assert all(term not in swift for term in ['.jpeg', '.tiff', 'case flat =', 'formats[54]', 'import CoreML'])
assert swift.count('CIContext(mtlDevice:') == 1
assert 'batchMS.append' in swift and 'step("bulb_5s")' in swift and 'if idle >= 300' in swift
print('PASS GPU pipeline names, batch bindings, scratch and half-only preview sampling', len(names))
