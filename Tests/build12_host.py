"""Deterministic P0 optics and queue proofs. No Apple frameworks or USB required."""
from collections import deque
from math import ceil, cos, exp, isclose, isfinite, log, log2, pi, sin, sqrt, tan
from pathlib import Path
import re
import struct

ROOT = Path(__file__).resolve().parents[1]
MSL = (ROOT / 'Metal/LongExpShaders.metal').read_text(encoding='utf8')
SWIFT = (ROOT / 'Camera/LongExpTypes.swift').read_text(encoding='utf8')


def dot(a, b):
    return sum(x*y for x, y in zip(a, b))


def apply(matrix, v):
    return [dot(row, v) for row in matrix]


def motion():
    block = SWIFT.split('let cameraFromDevice =')[1].split('])')[0]
    d = [list(map(int, xyz.split(','))) for xyz in re.findall(r'SIMD3\((.*?)\)', block)]
    assert d == [[0,-1,0],[-1,0,0],[0,0,-1]]
    assert [apply(d, col) for col in d] == [[1,0,0],[0,1,0],[0,0,1]]
    old = [[1,0,0],[0,-1,0],[0,0,-1]]

    def warp(basis, axis, angle, ray):
        # Project a fixed world point back into the moving camera.
        x, y, z = apply(zip(*basis), ray)
        c, s = cos(angle), sin(angle)
        v = [(x,c*y+s*z,-s*y+c*z), (c*x-s*z,y,s*x+c*z), (c*x+s*y,-s*x+c*y,z)][axis]
        u, v, w = apply(basis, v)
        return u/w, v/w

    for a in [0.005, 0.02, -0.02]:
        for axis, expected in enumerate([(tan(a),0), (0,-tan(a)), (0,0)]):
            got = warp(d,axis,a,[0,0,1])
            for x, y in zip(got,expected):
                assert abs(x-y) < 1e-12
            if axis < 2:
                before = warp(old,axis,a,[0,0,1])
                err = sqrt(sum((x-y)**2 for x,y in zip(before,got)))
                assert abs(err-sqrt(2)*abs(tan(a))) < 1e-12
        u,v = warp(d,2,a,[0.1,0,1])
        assert abs(u-0.1*cos(a))+abs(v-0.1*sin(a)) < 1e-12
    for step in [2,4,8,16,32]:
        for i in range(ceil(3024/step)):
            uv = (i*step+1)/3024
            recovered = ((uv*3024-.5)-.5)/step
            assert abs(recovered-i) < 1e-10
    assert 'r.rx + (next.rx-r.rx)' in (ROOT/'Diagnostics/ReadoutTrace.swift').read_text(encoding='utf8')
    # |H| of [1 4 6 4 1]/16 = cos(w/2)^4, box = cos(w/2).
    gain = -60*log2(cos(pi/3.2))/log2(10)
    assert 15.2 < gain < 15.4
    print('PASS pitch/yaw/roll, old Wide errors %.3f and %.3f px, binomial %.2f dB' %
          (sqrt(2)*2980*tan(.005),sqrt(2)*2980*tan(.02),gain))


def exposure():
    ladder = [30,15,10,5,2,1]
    full = {fps: 1/fps-eps for fps,eps in zip(ladder,[.0003,.0004,.0004,.0005,.001,0])}
    for aperture,low,high in [(1.6,35,7840),(2.4,18,1728)]:
        for trails in (False,True):
            last = None
            for i in range(-400,1601):
                ev = i/100
                scene = 100*aperture**2/2**ev
                t = min(scene/low,1/30)
                iso = min(high,scene/t)
                offset = log2(t*iso/scene)
                meter = t*iso*2**(-max(-12,min(12,offset)))
                assert isclose(meter,scene)
                assert (log2(low/meter)>1) == (ev>1+log2(100*aperture**2/low))
                raw = max(low,min(high,meter))
                assert low <= raw <= high
                protection = min(1,max(0,(10-ev)/8)) if trails else 0
                target = meter/2**protection
                for limit in ladder:
                    fps = next((k for k in ladder if k <= limit and full[k] >= target/high),1)
                    duration = max(.000015,min(full[fps],target/low))
                    gain = max(low,min(high,target/duration))
                    assert 0 < duration*fps <= 1 and fps <= limit
                    assert isclose(duration*gain,min(target,high))
                    if duration*fps < .5:
                        nd = log2(full[fps]*low/target)
                        assert isclose(duration*2**nd,full[fps])
                    if limit == 30:
                        value = log2(duration*gain)
                        if last is not None:
                            assert 0 <= last-value+1e-12 < .010001
                        last = value
            if not trails:
                daylight = [log2(full[30]*low*2**ev/(100*aperture**2)) for ev in (14,16)]
                print('PASS f/%.1f EV -4..16, daylight ND %.3f / %.3f, Bulb block above EV %.3f' %
                      (aperture,*daylight,1+log2(100*aperture**2/low)))
    before = 7800*.029999*2**.49
    after = 7800*.030001*2**.51
    assert abs(log2(after/before)-.02) < .0001
    print('PASS 30 ms/-0.5 EV boundary %.5f stops for a 0.02-stop change' % log2(after/before))
    # Unlike the previous white blend, this key never expands contrast.
    last = 0
    for i in range(1,20001):
        x = i/10000
        a, b = x-.06, .04/3
        mapped = x if a <= 0 else .06+a*b/(a+b)
        assert 0 < mapped-last <= .00010000001
        last = mapped
    assert abs((.08124285+.09929683)**(1/.45)/(1.09929683**(1/.45))-.08124285/4.5) < 1e-8
    for fps in ladder:
        mass, peak = 0., 1.
        for _ in range(4*fps):
            decay = 2**(-1/(4*fps))
            mass += log(decay)
            peak *= decay
        assert isclose(exp(mass),.5) and isclose(peak,.5)
    print('PASS continuous meter, monotone Bulb knee, BT.709 join and single Comet decay')


def f32(x):
    try:
        return struct.unpack('f',struct.pack('f',x))[0]
    except OverflowError:
        return float('inf') if x > 0 else -float('inf')


def solver():
    def accepts(h):
        scale = max(h[i][i] for i in range(8))
        diag = []
        total = 0
        for i in range(8):
            for j in range(i):
                for k in range(j):
                    h[i][j] = f32(h[i][j]-f32(f32(h[i][k]*h[j][k])*diag[k]))
                h[i][j] = f32(h[i][j]/diag[j])
            v = h[i][i]
            for k in range(i):
                v = f32(v-f32(f32(h[i][k]**2)*diag[k]))
            if not isfinite(v) or not v > max(1e-6,scale*1e-6):
                return False
            diag.append(v)
            total = f32(total+f32(log(v)))
        return isfinite(total) and total >= log(1e-6)

    def diagonal(values):
        return [[f32(v) if i==j else 0. for j in range(8)] for i,v in enumerate(values)]

    old = 1
    for pivot in [1e10]*4+[0]*4:
        old = f32(old*pivot)
    assert old != old and not old < 1e-6
    for bad in [0,-1,1e-9,1e2,float('inf'),float('nan')]:
        assert not accepts(diagonal([1e10]*7+[bad]))
    assert accepts(diagonal([1e10]*8))
    assert not accepts(diagonal([.1]*8))
    rank7 = diagonal([1]*8)
    rank7[0][1] = rank7[1][0] = 1
    assert not accepts(rank7)
    # H_j has already replaced H_(j-1) before its SSE arrives.
    def best(errors):
        retained, minimum = 0, float('inf')
        for j, value in enumerate(errors):
            if not value <= minimum*1.001:
                break
            if value <= minimum:
                retained, minimum = j, value
        return retained
    assert best([1,.5,.501]) == best([1,.5,float('nan')]) == 1
    assert best([1,.5,.5001,.5002]) == 1 and best([1,.5,.2,.1]) == 3
    assert 'state.correction=state.best' in MSL and 'logDet+=log(v)' in MSL
    print('PASS float32 overflow -> NaN reproduced, bad pivots rejected, best IC-LK retained')


def queue(frames, fps, service, slots, write=.012, disk=60, adaptive=False):
    # Discrete events. Two final RAM slots belong to asynchronous writers.
    # Account for CPU upload and readback while a single long-run GPU slot is busy.
    released, gpu, waiting = [], deque(), deque()
    batch = min(6,fps)
    consumed = []
    peak = spills = 0
    writer = worker = 0.
    duration, now, last, baseline = frames/fps, 0., -1., 0
    for i in range(frames):
        if now >= duration-.5/fps:
            break
        released = [t for t in released if t > now]
        memory = 6 if slots == 1 else 7
        if len(released) >= memory+2:
            return 'RAM full',spills,peak
        start = max(now,worker)
        if i%batch == 0 and len(gpu) >= slots:
            start = max(start,gpu.popleft())
        if len(released) >= memory:
            while waiting and waiting[0] <= now:
                waiting.popleft()
            if len(waiting) >= disk:
                return 'disk full',spills,peak
            spills += 1
            writer = max(writer,now)+write
            released.append(writer)
            worker = max(start,writer)+.012+.003
            waiting.append(worker)
        else:
            worker = start+.003
            released.append(worker)
        consumed.append((worker,i))
        peak = max(peak,len(released))
        if i%batch == batch-1 or i == frames-1:
            gpu.append(max(worker,gpu[-1] if gpu else 0)+service)
        # The watch reads queued work after the asynchronous write is scheduled.
        depth = sum(ready > now for ready,_ in consumed[-80:])
        if adaptive and depth >= 8 and spills-baseline >= 3 and now-last >= 1 and fps > 10:
            # Apply at the next interval, holding the original shutter.
            baseline, last = spills,now
            fps = 15 if fps == 30 else 10
        now += 1/fps
    assert [i for _,i in sorted(consumed)] == list(range(len(consumed)))
    assert now >= duration-.5/fps
    return 'drained',spills,peak


def streaming():
    for seconds,fps,service in [(3,30,.206414),(5,30,.206414),(9,15,.35),(15,15,.35),
                                (30,15,.35),(60,10,.45),(120,5,.9),(600,2,.65),(30,1,.45)]:
        result = queue(seconds*fps,fps,service,2 if seconds < 9 else 1)
        assert result[:2] == ('drained',0),result
        print('PASS %ds x %d fps @ %.1f ms/%d, peak RAM tickets %d, no simulated spills' %
              (seconds,fps,service*1000,min(6,fps),result[2]))
    # Pessimistic bound: double Build 10's maximum three-frame GPU time.
    for fps,frames,slots in [(30,150,2),(15,450,1)]:
        assert queue(frames,fps,.412829,slots)[0] == 'disk full'
        guarded = queue(frames,fps,.412829,slots,adaptive=True)
        assert guarded[0] == 'drained'
        print('PASS simulated %.3f ms/6 overload from %d fps, %d spills with step-down' %
              (412.829,fps,guarded[1]))
    stress = queue(89,30,.3,2)
    assert stress[0] == 'drained' and stress[1] > 0
    assert queue(450,15,.8,1)[0] == 'disk full'
    assert queue(450,15,.8,1,write=.3)[0] == 'RAM full'
    assert queue(450,15,.8,1,disk=0)[0] == 'disk full'
    # Worst state is Trails. Include staging, queue storage and both pyramids.
    pyramid = sum(4032//2**i*ceil(3024/2**i)*4 for i in range(1,6))
    for copies in [12,15]:
        delta = 4032*3024*(64+copies*1.5)+pyramid+112*2**20
        assert delta+311_118_000 < 1450*2**20
    raw = 4032*3024*38+4224*3024*(2*8+2)+288*2**20
    assert raw+311_118_000 < 1450*2**20
    print('PASS eight-frame RAW reserve %.2f MiB' % (raw/2**20))
    print('PASS FIFO partial flush, %d stress spills, bounded exhaustion, %.2f MiB long-run reserve' %
          (stress[1],delta/2**20))


if __name__ == '__main__':
    motion()
    exposure()
    solver()
    streaming()
