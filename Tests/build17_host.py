"""Run at repo root with ZIG set. The DNG corpus and PS 5.1 are mandatory."""
import os
import re
import build12_clang
from pathlib import Path
import subprocess
import tempfile

from build17_raw import run as replay


def read(name):
    return Path(name).read_text(encoding='utf8')


def compare_blends(directory):
    old = subprocess.check_output(['git','show',
        '0a29ace274a531118245cae86085230e7b11810b:Metal/LongExpShaders.metal']).decode()
    base = build12_clang.translate_blend(old[old.index('inline float3 opticalSkirt'):old.index('inline float median9')])
    source = build12_clang.source.replace(build12_clang.blend,
        'namespace old {\n'+base+'\n}\n'+build12_clang.blend)
    source = source.replace('float4 fused[12]={}', 'float4 prior[12]={},fused[12]={}')
    source = source.replace('a.warmupFrames=15;', 'a.warmupFrames=0;')
    source = source.replace('b.motionScale=1; b.readNoiseB=.000016f; b.huberK=1.345f;',
                            'b.motionScale=mode==1?2:1; b.readNoiseB=.000016f; b.huberK=mode==1?2:1.345f;')
    calls = source[source.index('            video_trails_batch('):source.index('            for(int j=0;j<12;j++)')]
    previous = calls.replace('video_', 'old::video_').replace('fused','prior')
    source = source.replace(calls,previous+calls+
        '            assert(!__builtin_memcmp(prior,fused,sizeof(prior)));\n')
    assert 'old::video_smooth_batch' in source and 'old::video_trails_batch' in source and 'mode==1?2:1' in source
    # Repeat with 1..6 lanes per batch and the actual 6+tail partition.
    source = source.replace('for(uint mode=0;', 'for(uint size=1;size<=7;size++) for(uint mode=0;')
    source = source.replace('float4 v[6]={};','if(size<=6) n=min(size,93-start);\n            float4 v[6]={};')
    assert 'min(size,93-start)' in source
    cpp = directory/'blends.cpp'
    cpp.write_text(source,encoding='utf8')
    args=[os.environ['ZIG'],'c++','-I.','-std=c++17','-O2','-UNDEBUG','-ffp-contract=off',
          '-fno-fast-math','-Wall','-Wextra','-Werror',str(cpp)]
    exe = directory/'blend.exe'
    subprocess.run(args+['-o',exe],check=True)
    subprocess.run([exe],check=True)
    print('PASS Build 16 vs current bitwise FP32 batch state, 1..6 frames, decay, water, crowds, dropped warp')
    ir = directory/'blend.ll'
    subprocess.run(args+['-S','-emit-llvm','-o',ir],check=True)
    lines=ir.read_text().splitlines()
    for i,line in enumerate(lines):
        if line.startswith('define ') and 'video_smooth_batch' in line:
            ops = [op for row in lines[i+1:lines.index('}',i)] for op in
                   re.findall(r'= (fadd|fsub|fmul|fdiv|fcmp|shufflevector)\b',row)]
            print('Clang static Smooth IR', '16' if '3old' in line else 'current',
                  {op:ops.count(op) for op in sorted(set(ops))})


def clang():
    # Reproduce B17's actual SIMD gather against its immutable source.
    # The current direct kernels are compared to B16 below and to both in B18.
    def pinned(name):
        return subprocess.check_output(['git','show','415dcd7db5718fdfb266eb0d41fe95debaadfd02:'+name]).decode()
    shader = pinned("Metal/LongExpShaders.metal")
    center = shader[shader.index("inline float2 batchCenter"):shader.index("// The camera's 420f planes")]
    center = center.replace("float2(0.0f)","(float2)0.f").replace("float2(g)","__builtin_convertvector(g,float2)")
    center = center.replace("float2 dim=float2(float(y.get_width()),float(y.get_height()));",
                            "float2 dim={float(y.get_width()),float(y.get_height())};")
    assert shader.count("centered=batchCenter(gid,luma[0],batch.y)") == 2
    shared = shader[shader.index("inline float2 sharedUV"):shader.index("inline float4 batchPixel")]
    assert shared.count('.read(') == 3 and shared.count('simd_shuffle(') == 8
    assert shader.count("input=batchPixel(") == 2
    assert "simd_all(valid)" in shader and "if (!simd_all(all(offset<=uint2(4,3)) && all(rel<=uint2(8,4))))" in shader
    assert "MTLSize(width: 8,height: 8,depth: 1)" in pinned("Processing/LongExpBlender.swift")
    assert 4032%8 == 3024%8 == 0
    assert 'p.warmupFrames = 0' in read('Processing/LongExpBlender.swift')
    assert 'if (p.exposureScale==1.0f) return rgb;' in shader
    assert 'p.exposureScale = 1' in read('Processing/LongExpBlender.swift')
    assert 'case 31...60: return 10' in read('Camera/LongExpTypes.swift')
    assert '#include "../Diagnostics/ReadoutEdge.h"' in read('App/LumenRaw-Bridging-Header.h')
    assert "state.threadExecutionWidth == 32" in read("Metal/PipelineCache.swift")
    # Snapshot the actual per-lane values on pass 1, then replay the shuffles.
    shared = shared.replace('    uint i=', '    lanes[lane]=v;\n    uint i=')
    assert shared.count("lanes[lane]=v;") == 2
    with tempfile.TemporaryDirectory() as d:
        compare_blends(Path(d))
        unit = Path(d)/"gather.cpp"
        unit.write_text(read("Tests/Build17Gather.cpp").replace('// EXTRACT',center+shared), encoding='utf8')
        for compiler, inputs in [('c++', ['-std=c++17',str(unit)]),
                                 ('cc', ['-std=c11','Tests/Build17.c','Processing/CheckpointCRC.c'])]:
            exe = Path(d)/(compiler+'.exe')
            subprocess.run([os.environ['ZIG'],compiler,'-O2','-UNDEBUG','-fno-fast-math','-ffp-contract=off',
                            '-Wall','-Wextra','-Werror',*inputs,'-o',exe],check=True)
            subprocess.run([exe],check=True)
    n=4032*3024*6
    print('Historical B17 coherent-block counts, logical instructions before cache')
    for aligned in (True,False):
        old, new=(8,3) if aligned else (5,2)
        print('aligned' if aligned else 'tripod', 'reads',old*n,'->',new*n,
              'R8+RG8 bytes',(old+4)*n,'->',(new+1)*n,
              'float2 shuffles',(8 if aligned else 4)*n,'unit-scale multiplies bypassed',3*n)


def shutter():
    src=read('Camera/LongExpTypes.swift')
    assert 'if requested >= 0.015, requested < Self.exposure(fps) {' in src
    assert 'let nearest = 1 / (1 / requested).rounded()' in src
    def target(fps,t):
        limit=1/fps-(.0003 if fps>=30 else .0004 if fps>=10 else .0005 if fps>=5 else .001)
        return min(limit,1/int(1/t+.5)) if .015<=t<limit else t
    for fps in (2,5,10,15,30):
        for k in range(fps,34):
            assert target(fps,1/k)==1/k
            if k>fps:
                assert target(fps,1/(k-.45))==1/k
        assert target(fps,.01499)==.01499
    assert target(2,.48)==.499 and .5-.499>.0005
    assert target(5,1/8.4999)==1/8 and target(5,1/8.5)==1/9 and target(5,1/8.5001)==1/9
    for us in (114837,117229,114161,114161,114837,114161):
        assert abs(us/1e6-.111105)>.0005 and target(5,us/1e6)==1/9
    for us in range(114161,117230):
        assert abs(target(5,us/1e6)-.111105) < .0005
    print("PASS reciprocal 1/2..1/33, full duty, all 3069 microsecond values on dim 5 fps rung")


def lifecycle():
    surface=read('Metal/Preview.swift')
    finder=read('UI/MetalFinder.swift')
    runner=read('Diagnostics/USBTestRunner.swift')
    remote=read('Diagnostics/USBRemote.swift')
    for flag in ('autoResizeDrawable = true','metal.drawableSize = size','scale.isFinite, scale > 0',
                 'UIApplication.didBecomeActiveNotification','UIScene.didActivateNotification','retryAttachment()'):
        assert flag in finder
    for reason in ('detached','rotation','drawableSize','backoff','nextDrawableNil','textureMismatch','cmdError'):
        assert '.'+reason in surface
    assert 'target.texture.width' in surface and 'command.error' in surface
    assert 'surface.renderedFrames > initial, surface.drawableFailures == 0' in runner
    assert runner.index('step("live_preview")') < runner.index('try await probes()')
    assert 'freshHistogram(after: initial)' in runner and 'freshHistogram(after: initial)' in remote
    assert 'h.histogramGeneration == generation' in surface and 'dropFirst(769)' in surface
    assert 'current.generation == generation' in surface
    assert 'path: .developing' in read('Processing/LongExpBlender.swift')
    assert 'surface?.invalidate()' in read('Camera/CameraEngine.swift')
    assert 'phase != .background' in read('UI/CameraView.swift')
    assert 'usbMode == .remote && !model.remoteFinished ? .wide : model.plan.lens' in read('UI/CameraView.swift')
    assert remote.index('let ack = try await receive') < remote.index('try files.removeItem(at: root)')
    assert 'metrics.batchThermal.count != 300' in remote and 'first+5 && $0.1 > first+5' in remote
    assert 'zip(means,means.dropFirst()).allSatisfy' in remote and 'metrics.checkpointFrames != [150,1050]' in remote
    # State machine oracle: delivery or a different GPU path cannot satisfy a live sample.
    def passes(active=True, size=1, texture=1, generation=2, completed=True, path='live',
               nil=0, hist=2, bins=(0,3), backoff=False):
        if not active or size<1 or nil or backoff or not completed or path!='live': return False
        return generation==2 and texture>=1 and hist==generation and any(bins[1:])
    assert passes(size=253.5,texture=254) and passes()
    for event in [dict(active=False),dict(size=0),dict(generation=1),dict(completed=False),
                  dict(path='developing'),dict(path='calibration'),dict(nil=1),dict(hist=1),
                  dict(bins=(123,0)),dict(bins=()),dict(backoff=True)]:
        assert not passes(**event)
    assert 'if loupe && expected.magnifier == nil { return nil }' in surface
    assert 'rotationTask?.cancel()' in finder and 'self?.updateSurface()' in finder
    print('PASS preview source and lifecycle model, stale generation, nil/backoff, command, path, Luma and session ownership')


def probes():
    import math
    trace=read('Diagnostics/ReadoutTrace.swift')
    for gate in ('dtFail','velLow','velHigh','skewFail','gyroFail','linearFail','dirCounts','gyroGapOffsets'):
        assert gate in trace
    assert 'guard a.track == b.track' in trace and 'radius = max(150,Int(ceil(6000*dt))+16)' in trace
    stream=read('Camera/ContinuousCapture.swift')
    assert stream.index('trace.add(')<stream.index('display?.offer(image)') and 'free.wait(timeout: .now())' in stream
    # Tilted bidirectional edge, clock shift and missing gyro interval.
    v=[5600*math.sin(i/13) for i in range(210)]
    skew=[7+.014*x for x in v]
    centered=lambda seq:[x-sum(seq)/len(seq) for x in seq]
    fit=sum(x*y for x,y in zip(centered(v),centered(skew)))/sum(x*x for x in centered(v))
    assert abs(fit-.014)<1e-12 and max(abs(x)/30 for x in v)<216
    def cost(shift):
        return sum((x-5600*math.sin((i+30*(shift-7)/1000)/13))**2 for i,x in enumerate(v))
    assert min(range(-50,51),key=cost)==7
    assert 'span <= 0.035' in trace and 'guard best.isFinite' in trace
    assert 'abs(v) > 80' in trace and 'abs(v) < 6000' in trace
    src=read('Diagnostics/PhotonTransfer.swift')
    for clause in ('!variance.isFinite || variance <= 0','!mean.isFinite || abs(mean) >= 0.015','n <= 3500'):
        assert clause in src
    def failures(var,mu,n):
        return (not math.isfinite(var) or var<=0,not math.isfinite(mu) or abs(mu)>=.015,n<=3500)
    assert failures(0,0,4096)==(1,0,0) and failures(.1,-.015,4096)==(0,1,0)
    assert failures(.1,0,3500)==(0,0,1) and failures(math.nan,math.inf,0)==(1,1,1)
    assert failures(.1,.03,4096)==(0,1,0) and not any(failures(1e-8,0,4095))
    print('PASS simulated 14 ms readout / 7 ms offset, velocity bounds, dark-pair thresholds and nonfinite values')


def main():
    clang()
    shutter()
    lifecycle()
    probes()
    for shell in ('powershell.exe','pwsh'):
        # Let each edition build its own module path. Inheriting pwsh's
        # Microsoft.PowerShell.Utility first hides Get-FileHash on 5.1.
        env = {k:v for k,v in os.environ.items() if k.upper() != 'PSMODULEPATH'}
        for test in ('MatrixChecks','CollectorChecks','Build17Checks'):
            with tempfile.TemporaryDirectory() as folder:
                env['LR_OFFLINE_DIR'] = folder
                subprocess.run([shell,'-NoProfile','-File',f'Tests/{test}.ps1'],env=env,check=True)
    replay()


if __name__=='__main__':
    main()
