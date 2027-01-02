"""Build 18 host gate. Run at the repo root with ZIG set and both baseline commits available."""
from pathlib import Path
import ctypes as ct
from itertools import product
import os
import re
import subprocess
import tempfile

import numpy as np

import build12_clang as clang
from build13_host import compile_shaders

BASE = {16: '0a29ace274a531118245cae86085230e7b11810b',
        17: '415dcd7db5718fdfb266eb0d41fe95debaadfd02'}


def read(path, version=18):
    if version == 18:
        return Path(path).read_text(encoding='utf8')
    return subprocess.check_output(['git','show',BASE[version]+':'+path]).decode('utf8')


def part(s, start, end):
    a = s.index(start)
    return s[a:s.index(end,a+len(start))]


def costs(body):
    # Local SSA proxy. Walk backward through each straight-line block.
    # Ignore labels, metadata, cross-block liveness, phi edges and allocation.
    peak = count = 0
    live = set()
    for line in reversed(body):
        if not line.startswith('  '):
            live.clear()
            continue
        if ' = phi ' in line:
            continue
        count += bool(re.search(r' = (fadd|fsub|fmul|fdiv|fneg|fcmp)\b',line))
        lhs, _, rhs = line.partition(' = ')
        live.discard(lhs.strip())
        uses = re.sub(r'label %\w+', '', rhs or line)
        live.update(re.findall(r'%\d+',uses))
        peak = max(peak,len(live))
    return count, peak


def batches(tmp, shaders):
    # Use identical linear input in all three blend kernels. The gather and
    # transfer are tested separately, so their costs are excluded from IR.
    units = []
    for version in (16,17):
        code = part(shaders[version],'inline float3 opticalSkirt','inline float median9')
        units.append('namespace b%d {\n%s\n}\n' % (version,clang.translate_blend(code)))
    stub = '''float4 batchPixel(Tex y,Tex uv,uint2 g,const LRLinearizeParams& p,
                 const float* rows,const WarpState& w,bool a,uint,float2) {
    return videoPixel(y,uv,g,p,rows,w,a);
}
'''
    source = clang.source.replace(clang.blend,stub+''.join(units)+clang.blend)
    source = source.replace('float4 fused[12]={}', 'float4 v16[12]={},v17[12]={},fused[12]={}')
    source = source.replace('a.warmupFrames=15;', 'a.warmupFrames=0;')
    source = source.replace('b.motionScale=1; b.readNoiseB=.000016f; b.huberK=1.345f;',
                            'b.motionScale=mode==1?2:1; b.readNoiseB=.000016f; b.huberK=mode==1?2:1.345f;')
    source = source.replace('for(uint mode=0;', 'for(uint size=1;size<=7;size++) for(uint mode=0;')
    source = source.replace('float4 v[6]={};','if(size<=6) n=min(size,93-start);\n            float4 v[6]={};')
    calls = part(source,'            video_trails_batch(','            for(int j=0;j<12;j++)')
    before = ''.join(calls.replace('video_',f'b{i}::video_').replace('fused',f'v{i}')
                     .replace('batch,at)', 'batch,at,0)' if i==17 else 'batch,at)') for i in BASE)
    checks = ''.join(f'assert(!__builtin_memcmp(v{i},fused,sizeof(fused)));\n' for i in BASE)
    assert before.count('batch,at,0)') == 2 and 'min(size,93-start)' in source
    source = source.replace(calls,before+calls+checks)
    cpp, exe, ir = tmp/'batches.cpp', tmp/'batches.exe', tmp/'batches.ll'
    cpp.write_text(source,encoding='utf8')
    args = [os.environ['ZIG'],'c++','-I.','-std=c++17','-O2','-UNDEBUG','-ffp-contract=off',
            '-fno-fast-math','-Wall','-Wextra','-Werror',str(cpp)]
    subprocess.run(args+['-o',exe],check=True)
    subprocess.run([exe],check=True)
    print('PASS B16/B17/B18 bit-identical state, 1..6, tails, dropped warp, decay, warmup holes 0')
    subprocess.run(args+['-S','-emit-llvm','-o',ir],check=True)
    lines = ir.read_text().splitlines()
    for kernel in ('video_trails_batch','video_smooth_batch'):
        helper = 'trailObservation' if 'trails' in kernel else 'smoothObservation'
        results = {}
        for i,line in enumerate(lines):
            if line.startswith('define ') and (kernel in line or helper in line):
                version = 16 if 'b16' in line else 17 if 'b17' in line else 18
                alu,live = costs(lines[i+1:lines.index('}',i)])
                total,peak = results.get(version,(0,0))
                results[version] = total+alu,max(peak,live)
        assert set(results)=={16,17,18} and all(min(v)>0 for v in results.values())
        assert all(cur<=old for i in BASE for cur,old in zip(results[18],results[i])),results
        print(kernel,'Clang blend IR (static FP ALU, peak local live SSA values)',sorted(results.items()))
    print('IR is a host proxy. Only a Metal build and A16 counters can measure physical registers or occupancy.')


def gathers(shaders):
    a,b,c = (shaders[i] for i in (16,17,18))
    new = part(c,'inline float3 videoCode','inline float3 opticalSkirt')
    ref = part(a,'inline float3 videoCode','inline float3 opticalSkirt')
    assert 'if (lrVideoFast || (!p.is10Bit && p.isFullRange))' in new
    generic = new.replace('lrVideoFast || (!p.is10Bit && p.isFullRange)','!p.is10Bit && p.isFullRange')
    assert generic.replace('batchPixel','videoPixel').replace('bool aligned, float2 centered','bool aligned').replace(
        'warpCentered(centered,','warpPoint((q+0.5f)/dim,') == ref
    assert part(c,'inline float2 warpCentered','inline float3 videoCode') == part(
        b,'inline float2 warpCentered','inline float3 videoCode')
    assert 'batchCenter(at,yPlane,uint(aligned))' in c
    assert 'if (lrVideoFast || p.exposureScale==1.0f) return rgb;' in c and 'p.exposureScale = 1' in read('Processing/LongExpBlender.swift')
    assert 'MTLSize(width: 8,height: 8' not in read('Processing/LongExpBlender.swift')
    assert 'MTLSize(width: 16,height: 16' in read('Processing/LongExpBlender.swift')
    cache = read('Metal/PipelineCache.swift')
    for boundary in ('state.maxTotalThreadsPerThreadgroup >= 256','state.staticThreadgroupMemoryLength <= 32768',
                     'state.threadExecutionWidth == 32','fast.maxTotalThreadsPerThreadgroup >= state.maxTotalThreadsPerThreadgroup',
                     'fast.staticThreadgroupMemoryLength <= state.staticThreadgroupMemoryLength'):
        assert boundary in cache
    print('Aligned coherent 6-frame source, scalar coordinate divisions / unit RGB multiplies / float2 shuffles')
    for version,shader in shaders.items():
        path = part(shader,'inline float3 videoCode','inline float median9')
        hoist = path.count('centered=batchCenter(gid,luma[0],batch.y)')
        skip = 'p.exposureScale==1.0f) return rgb;' in shader
        counts = (2 if hoist==2 else 12,0 if skip else 18,6*path.count('simd_shuffle('))
        print('B%d'%version,counts)
        assert counts == {16:(12,18,0),17:(2,0,48),18:(2,0,0)}[version]
    hot = re.sub(r'//.*','','\n'.join(part(c,'inline float3 videoCode','inline float median9').splitlines()))
    assert not re.search(r'[%/]\s*[56]u?\b|simd_|\.sample\(',hot)
    # Test a complete perimeter for both planes and both chroma sitings.
    # Include fractional edge warps and inward/outward movement on every axis.
    size = np.array([4032,3024],np.int32)
    xs,ys = np.arange(size[0]),np.arange(size[1])
    def edge(a,b): return np.stack(np.broadcast_arrays(a,b),axis=-1)
    border = np.vstack((edge(xs,0),edge(xs,3023),edge(0,ys),edge(4031,ys))).astype('f')
    errors = [0,0]
    for shift in [(0,0),(.125,-.25),(-.25,.5),(1.75,-1.5)]:
        q = border + np.array(shift,'f')
        valid = ((q>=0)&(q<=size-1)).all(axis=1)
        for plane,offset in [(0,0),(1,0),(1,-.25)]:
            dim = size >> plane
            f = q[valid] if not plane else q[valid]*.5+np.array([offset,-.25],'f')
            pos = np.clip(f,0,dim-1)
            lo = pos.astype('i')
            hi = np.minimum(lo+1,dim-1)
            def value(x,y): return ((x*17+y*43)%251).astype('f')
            def bilinear(lo,hi,w):
                a = value(*lo.T)*(1-w[:,0])+value(hi[:,0],lo[:,1])*w[:,0]
                b = value(lo[:,0],hi[:,1])*(1-w[:,0])+value(*hi.T)*w[:,0]
                return a*(1-w[:,1])+b*w[:,1]
            base = np.floor(f).astype('i')
            oracle = bilinear(np.clip(base,0,dim-1),np.clip(base+1,0,dim-1),f-base)
            errors[plane] += np.count_nonzero(oracle != bilinear(lo,hi,pos-lo))
    assert not any(errors)
    print('PASS full-perimeter luma/chroma clamp mismatches %d/%d' % tuple(errors))


def staging():
    src = read('Processing/LongExpBlender.swift')
    settings = read('Camera/LongExpTypes.swift')
    assert 'batchSize + 3' in settings and 'reusesSnapshot ? 2 : 1' in settings
    assert 'case 31...60: return 10' in settings
    # One long-run permit, 12 direct pairs, two writer slots, one read slot.
    # The camera callback never owns a drawable or waits for a GPU permit.
    copy = part(src,'    func copy(_ buffer:', '    var congested:')
    preview = part(src,'    private func schedulePreview','    private func renderPreview')
    assert 'CVPixelBufferUnlockBaseAddress' in copy and 'wait(' not in copy and 'drawable' not in copy
    assert 'control.drop("Video staging busy")' in copy and 'let spill = pool.count <= 2' in copy
    assert 'previewFree = DispatchSemaphore(value: 1)' in src and 'maximumDrawableCount = 3' in read('UI/MetalFinder.swift')
    assert preview.index('previewFree.wait(timeout: .now())') < preview.index('previewWorker.async') < preview.index('.drawable(')
    assert 'backlog?.congested != true' in preview and preview.count('previewFree.signal()') == 2
    assert preview == part(read('Processing/LongExpBlender.swift',17),
                           '    private func schedulePreview','    private func renderPreview')
    def simulate(batch_ms,extra_ms,preview_ms):
        # FIFO with one outstanding preview and a shared ordered GPU queue.
        # Stop at the first spill, since stress30 disallows even one.
        done = gpu = preview_until = 0.
        shown = peak = 0
        released = []
        for i in range(1800):
            arrival = i*1000/30
            released = [end for end in released if end>arrival]
            depth = len(released)*6+i%6+1
            peak = max(peak,depth)
            if depth>12:
                return False,peak,shown
            if i%6==5:
                submit = max(arrival,done)+extra_ms
                done = max(submit,gpu)+batch_ms
                released.append(done)
                gpu = done
                if submit>=preview_until:
                    preview_until = gpu = done+preview_ms
                    shown += 1
        return True,peak,shown
    for t in (108.69,157.79,179.99,190.41):
        ok,peak,shown = simulate(t,5,5)
        assert ok and peak <= 12 and shown == 300
    for t in (214.20,284.27):
        assert not simulate(t,0,0)[0]
    assert not simulate(190.41,12,5)[0]
    assert simulate(157.79,0,50)[2] < 300
    print('PASS stress30 model, 1800 inputs, 300 preview opportunities at <180 ms + 5 ms CPU/5 ms preview,',
          'overload detected at 214.20/284.27 ms. Device timing remains open.')


def optics(tmp):
    api = compile_shaders(tmp)
    ptr = np.ctypeslib.ndpointer(dtype=np.float32,flags='C_CONTIGUOUS')
    api.develop.argtypes = [ptr,ptr]+[ct.c_int]*3+[ct.c_float]*6+[ct.c_int,ptr]
    y,x = np.mgrid[:128,:128]
    def develop(src,iso,enable):
        profile = np.zeros(19,'f')
        profile[[0,4,8]] = 1
        def smooth(t):
            u = np.clip(t,0,1)
            return u*u*(3-2*u)
        z = smooth(np.log2(iso/400))
        match = min(1,1.5*z)*(1-smooth((iso-800)/800)) if enable else 0
        profile[9] = max(smooth((iso-1600)/400),match)
        profile[18] = match
        out = np.empty((128,128,3),'f')
        limit = .001875*np.sqrt(max(1,iso/100))
        api.develop(src.astype('f'),out,128,128,3,z,1.e-6,.0001,1,1,limit,2,profile)
        return out[6:-6,6:-6]
    try:
        image = np.random.default_rng(18).uniform(-.02,.84,x.shape)
        for iso in (32,100,125,400,1600,2000,8000):
            assert np.array_equal(develop(image,iso,False),develop(image,iso,True))
        maxerr = 0.
        for iso,slope,shift,light in product((640,800),(0,.25,.5,1,2,-.5),(63,64),(.7,.83354)):
            edge = np.where(x>=slope*(y-64)+shift,light,.01)
            out = develop(edge,iso,True)
            assert np.all(np.isfinite(out))
            maxerr = max(maxerr,np.max(abs(out-edge[6:-6,6:-6,None])))
        assert maxerr < 1.e-6,maxerr
        print('PASS Wide ISO 640/800 neutral and clipped step error',maxerr,'unmodified low/high ISO crossover')
    finally:
        if os.name=='nt':
            import _ctypes
            _ctypes.FreeLibrary(api._handle)


def fits():
    src = read('Diagnostics/ReadoutTrace.swift')
    assert 'LongMath.cameraFromDevice * rate' in src and 'span <= 0.035' in src
    assert 'let distance = ultra ? h/6 : 3*h/8' in src and 'Double(h)/Double(2*distance)' in src
    assert 'searchMS = 100' in src and 'if boundary' in src and 'rms <= Self.maxResidual' in src
    assert 'rows.allSatisfy(ReadoutTrace.accepted)' in read('Diagnostics/USBTestRunner.swift')
    assert 'where ReadoutTrace.accepted(row)' in read('Diagnostics/USBRemote.swift')
    # Independent optical oracle. Exact pinhole rotation sampled at 30 Hz,
    # piecewise-linear rates at 100 Hz, analytic integral of each segment.
    stamps = np.arange(-30,731)/100
    t = np.arange(210)/30
    dt = 1/30
    for focal,direction in product((2980.,1485.),(-1,1)):
        def center(time):
            return focal*np.tan(direction*.12*np.sin(5*time))
        v = (center(t+dt)-center(t-dt))/(2*dt)
        valid = (abs(v)>80)&(abs(v)<6000)
        assert min((v>80).sum(),(v< -80).sum())>=6
        x = center(t)/focal
        for delay,flip in ((.072*direction,1),(.120*direction,1),(.072*direction,-1)):
            gyro = direction*flip*.6*np.cos(5*(stamps-delay-.002))
            c = np.r_[0,np.cumsum((gyro[1:]+gyro[:-1])*.005)]
            def integrated(time):
                i = np.searchsorted(stamps,time)-1
                w = time-stamps[i]
                return c[i]+w*(gyro[i]+50*w*(gyro[i+1]-gyro[i]))
            offsets = np.arange(-100,101)/1000
            mid = t[None,:]+offsets[:,None]+.002
            avg = (integrated(mid+dt)-integrated(mid-dt))/(2*dt)
            errors = (avg*focal*(1+x*x)-v)[:,valid]
            residual = np.sqrt(np.mean(errors**2,axis=1))/30
            index = residual.argmin()
            if abs(delay)>.1:
                assert abs(offsets[index])==.1
            elif flip==-1:
                assert residual.min()>3
            else:
                assert abs(offsets[index]-delay)<.0011 and residual.min()<.1
        h = 3024
        distance = h//6 if focal==1485 else 3*h//8
        gravity = .004*np.sin(3*t)
        tilt = h*np.tan(gravity)
        rows = (2+.012*v+tilt)*(2*distance/h)
        corrected = h*rows/(2*distance)-tilt
        fitted = np.polyfit(v[valid],corrected[valid],1)
        assert abs(fitted[0]-.012)<1e-10 and np.corrcoef(v,corrected)[0,1]>.999
        if focal==1485:
            assert 80*(distance/(3*h/8))**2 < 20
    print('PASS 12 ms readout, ±72 ms offsets, two lenses, both landscape signs, roll, reversed gyro and boundary rejection')


def lifecycle():
    model = read('UI/CameraModel.swift')
    view = read('UI/CameraView.swift')
    remote = read('Diagnostics/USBRemote.swift')
    assert '@State private var camera = CameraModel()' in read('App/LumenRawApp.swift')
    assert 'model.remoteScene(phase)' in view and 'USBRemote(' not in view
    owner = part(model,'    func remoteScene','    func terminateRemote')
    assert owner.index('remoteTask == nil') < owner.index('remoteTask = Task') < owner.index('usbConsumed = await session.run(id)')
    assert 'session.run(' not in model[model.index('    func connect('):]
    for token in ('freshHistogram(after: last)','live.histogram = bins','milliseconds(100)','defer { histogram.cancel() }'):
        assert token in owner
    assert 'operation?.cancel()' in remote and 'remoteTask?.cancel()' in model
    assert 'if foreground { polls += 1 }' in remote and 'guard epoch == generation, foreground' in remote
    assert remote.index('let ack = try await receive') < remote.index('acknowledged = true') < remote.index('try files.removeItem(at: root)')
    # Pause before or after consuming a command. A camera interruption
    # during a command produces exactly one failure receipt, never a replay.
    def simulate(events):
        running = active = consumed = False
        starts = stops = 0
        busy = None
        received, reports = [], {}
        for event in events:
            if event=='active':
                active = True
                if not running and not consumed:
                    starts += 1
                    running = True
            elif event=='ack':
                assert running and busy is None and len(received)==len(reports)
                running = False
                consumed = True
                stops += 1
            elif not running:
                continue
            elif event in ('inactive','background','interrupted'):
                active = False
                if event!='inactive' and busy is not None:
                    reports[busy] = 'interrupted'
                    busy = None
            elif event=='complete':
                if busy is not None:
                    reports[busy] = 'done'
                    busy = None
            elif event=='poll' and active and busy is None:
                busy = len(received)+1
                received.append(busy)
            # SwiftUI task cancellation has no mailbox owner to cancel.
        return starts,stops,received,reports
    for pause,cut in product(('inactive','background','interrupted'),range(3)):
        command = ['poll','complete']
        events = ['active','active']+command[:cut]+[pause,'viewCancel','poll','active','active']
        events += command[cut:]+command+['ack','active','poll']
        expected = 'interrupted' if pause!='inactive' and cut==1 else 'done'
        assert simulate(events)==(1,1,[1,2],{1:expected,2:'done'})
    # Simulate every entry/return direction and mixed runs of flat readings.
    finder = read('UI/MetalFinder.swift')
    guard = part(finder,'        @objc func orientationChanged()', '        func syncOrientation()')
    assert guard.index('direction.isValidInterfaceOrientation, direction != lastDirection') < guard.index(
        'lastDirection = direction') < guard.index('suspendSurface()') < guard.index('milliseconds(400)')
    assert guard.count('suspendSurface()')==1 and guard.count('Task.sleep')==1
    assert 'lastDirection = UIDevice.current.orientation' in finder
    directions = ('left','right','portrait','upsideDown')
    flats = ('faceUp','faceDown','unknown')
    cases = 0
    for start,end,a,b in product(directions,directions,flats,flats):
        last = start
        suspended = slept = 0
        for reading in (start,a,b,end,end):
            if reading not in directions or last==reading:
                continue
            last = reading
            suspended += 1
            slept += 400
        assert suspended == int(start!=end) and slept == 400*int(start!=end)
        cases += 1
    print('PASS single-consumer model, sequenced interruption, histogram and',cases,
          'pitch/rotation paths, same return 0 suspensions, 0 ms sleep')


def recovery():
    engine = 'Camera/CameraEngine.swift'
    old,new = read(engine,17),read(engine)
    # Verify both sides of the isolated block byte for byte, plus the
    # complete former body modulo the extra indentation of the else.
    a = '        applied = nil\n        do {\n'
    b = '            if !stopAfterShot && !options.diagnostic {'
    prefix = old[:old.index('            try videoCode(video,StreamCode.full,live: false)\n',old.index('let outcome: Result<LongImage?'))]
    assert prefix.endswith(a) and new.startswith(prefix)
    assert old[old.index(b):] == new[new.index(b):]
    block = new[len(prefix):new.index(b)]
    assert 'let slowVideo = !options.raw && control.metrics.fps == 1' in block
    assert block.index('try restorePreview(') < block.index('session.beginConfiguration()') < block.index('try videoCode(')
    assert 'surface.frameNumber > initial' in block and 'session.commitConfiguration()' in block
    fallback = block.split('            } else {\n')[-1].removesuffix('            }\n')
    assert ''.join(line[4:] for line in fallback.splitlines(True)) == old[len(prefix):old.index(b)]
    for path in ('Camera/LongExpTypes.swift','Processing/CheckpointStore.swift','Processing/CheckpointCRC.c',
                 'Metal/Preview.swift','Export/PhotoExporter.swift','Export/GainMap.swift','Export/GainPlanes.swift'):
        assert read(path)==read(path,17),path
    runner = read('Diagnostics/USBTestRunner.swift')
    remote = read('Diagnostics/USBRemote.swift')
    assert 'surface.frameNumber > initial, surface.renderedFrames > baseline' in runner
    assert 'm.surface.frameNumber > initial, m.surface.renderedFrames > first' in remote
    assert 'max(1.2,2.0/Double(fps)+0.5)' in remote and 'for _ in 0..<120' in remote
    for fps in [1,2,5,10,15,30]:
        budget = max(1.2,2/fps+.5)
        def fresh(delivery,completion):
            return 0<delivery<=budget and 0<completion<=budget
        assert fresh(1/fps+.3,1/fps+.31) and not fresh(.01,0.) and not fresh(0.,.05)
        assert not fresh(budget+.05,.1) and not fresh(.15,budget+.05)
    assert 'let ceiling = max(0.150,span+0.012)' in read('Processing/LongExpBlender.swift')
    for shutter in (.01,.03,.111,.25,.499):
        for offset in (-.072,0.,.072):
            span = max(shutter,shutter+offset)
            ceiling = max(.15,span+.012)
            for age in [0,.01,.15,.25]:
                remaining = shutter+offset-age
                budget = min(ceiling,max(.045,max(shutter,remaining)+.012))
                assert budget >= remaining+.01 and budget >= min(.15,max(.045,shutter+.012))
    print('PASS isolated 1 fps cleanup, fallback identical, quarantine, fresh input + render, gyro tail budgets')


def dark():
    transfer = read('Diagnostics/PhotonTransfer.swift')
    lab = read('Diagnostics/DeviceProbeRunner.swift')
    assert 'max(2.0/3567.0,3*spread)' in transfer and 'n <= 3500' in transfer
    assert 'retries < 2' in lab and 'abs(left-right) <= max(0.000001,t*0.03)' in lab
    for token in ('median','MAD','cutoff','min','max','low','high','invalid','rejected'):
        assert '"'+token+'"' in lab
    assert abs(20e-6-15e-6)>max(1.e-6,15e-6*.03)
    for retained in [2593,3500,3501,4096]:
        signal = np.r_[np.zeros(retained),np.full(4096-retained,.001)]
        noise = np.tile([-.0002,.0002],2048)
        a,b = signal+noise,signal-noise
        mean = (a+b)/2
        mid = np.sort(mean)[2048]
        limit = max(2/3567,3*np.sort(abs(mean-mid))[2048])
        mask = abs(mean-mid)<=limit
        assert mask.sum()==retained and (mask.sum()>3500)==(retained>3500)
        assert np.var((a-b)[mask])>0
    print('PASS simulated 2593/4096, 3500/3501 threshold, exposure mismatch and independent variance mask')

if __name__ == '__main__':
    shaders = {v: read("Metal/LongExpShaders.metal",v) for v in [16,17,18]}
    with tempfile.TemporaryDirectory() as d:
        batches(Path(d),shaders)
        optics(Path(d))
    gathers(shaders)
    staging()
    fits()
    lifecycle()
    recovery()
    dark()
