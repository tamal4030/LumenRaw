"""Build 15 host gates. From root, run python -B Tests/build15_host.py with NumPy and Clang or ZIG."""
from pathlib import Path
import ctypes as ct
import json
import os
import shutil
import subprocess
import sys
import tempfile
import numpy as np
from build14_host import compile_shaders, hp, ptr, W, H


def vectors(folder):
    root = Path('Docs/Codex/Verification')
    script = folder/'generate_vectors.py'
    shutil.copyfile(root/script.name,script)
    subprocess.run([sys.executable,'-B',str(script)],check=True)
    assert json.loads((folder/'TestVectors.json').read_bytes()) == json.loads((root/'TestVectors.json').read_bytes())


def timing():
    # Short and long Trails both reserve 15 copies including queue and spill staging.
    pixels = W*H
    pyramid_bytes = sum((W >> i)*((H+(1<<i)-1) >> i)*4 for i in range(1,6))
    reserve = 15*pixels*3//2+64*pixels+pyramid_bytes+112*2**20+3024*32+512*96+2*128*46*4
    assert reserve+311_118_000 < 1450*2**20
    print('PASS modeled handheld Trails reserve plus 311.118 MB MiB',(reserve+311_118_000)/2**20)
    for fps in [30,15,10,5,2,1]:
        period = 1/fps
        for previous in [1/30,.1,1]:
            limit = min(6,max(1,2*previous+4*period+period+.25))
            for delay in [.154,.252,.351,.52,.8]:
                for callback in [.01,.43,100]:
                    ready = next((i/100 for i in range(601)
                                  if i/100>=delay+min(period,.1) and i/100>=min(limit,callback)),None)
                    assert ready and ready<=limit+.011
            assert limit>=1 and limit<=6
    def check(pts,groups):
        if not np.all(np.isfinite(pts)) or sum(groups)!=len(pts) or min(groups)<2 or max(groups)>8:return False
        cuts = np.cumsum(groups)[:-1]
        for i,dt in enumerate(np.diff(pts),1):
            if not .98<=dt<=((1.75 if len(pts)<=5 else 2.2) if i in cuts else 1.05):return False
        return True
    gaps = [1.468671,1.468676,1.468669,1.603802,1.631965,1.571741,1.571740,1.661679]
    for gap in gaps:
        pts = np.cumsum([0,1.0002,1.0002,gap,1.0002])
        assert check(pts,[3,2]) and not check(pts,[2,3])
    for bad in [.97,1.751,2,4,np.nan,np.inf]:
        assert not check(np.cumsum([0,1,1,bad,1]),[3,2])
    for n in range(2,601):
        groups,left = [],n
        while left:
            take = 2 if left==4 else min(3,left)
            left -= take
            groups.append(take)
        times = np.cumsum([dt for size in groups for dt in [1.66]+[1.0002]*(size-1)])
        assert check(times,groups) and len(groups)==(n+2)//3
    print('PASS bounded convergence model, all 8 measured gaps, misplaced boundaries, stall and 2-600 s tails')


def motion():
    d = np.array([[0,-1,0],[-1,0,0],[0,0,-1.]])
    assert np.linalg.det(d)==1
    t = np.arange(0,2.01,.01)
    rate = .06*np.cos(2*np.pi*8*t)
    angle = np.r_[0.,np.cumsum(.005*(rate[1:]+rate[:-1]))]
    def pose(x):
        i = np.searchsorted(t,x)-1
        return angle[i]+.5*(x-t[i])*(rate[i]+np.interp(x,t,rate))
    # Sustained sub-threshold pan. Build 14's extra IIR bias would
    # discard most of the calibrated rate if integrated as-is.
    kept = .002*5*2980
    old = .002*.01*2980*np.sum(.98**np.arange(1,501))
    assert kept-old>26 and 'if !handheldVideo && simd_length(rate)' in Path('Motion/GyroAligner.swift').read_text()
    print('PASS 5 s sustained slow pan, Wide displacement old filter vs calibrated px',old,kept)
    for f in [2980.,1485.]:
        k = np.array([[f,0,2016],[0,f,1512],[0,0,1]])
        c,s = np.cos(.01),np.sin(.01)
        for i in range(3):
            a = np.eye(3)[i]
            skew = np.cross(a,np.eye(3)).T
            rot = np.eye(3)-s*skew+(1-c)*skew@skew
            h = k@d@rot@d.T@np.linalg.inv(k)
            q = h@[2016+100*(i==2),1512,1]
            assert np.allclose(q[:2]/q[2]-[2016,1512],[(f*s/c,0),(0,-f*s/c),(100*c,100*s)][i])
        rows = np.arange(H)/H-.5
        at = .12+rows*.012
        now = .44+rows*.012
        error = f*abs((pose(now)-pose(at))-.06*(np.sin(16*np.pi*now)-np.sin(16*np.pi*at))/(16*np.pi))
        assert error.max()<.16
        # Every point of the full sensor. A large rotation remains
        # recoverable, while a short interval of high motion is blurred.
        x = np.arange(W)[None,:]-2016
        y = np.arange(H)[:,None]-1512
        theta = (.02+pose(now)-pose(at))[:,None]
        z = np.cos(theta)-np.sin(theta)*x/f
        qx = (np.cos(theta)*x+f*np.sin(theta))/z
        qy = y/z
        coverage = np.mean((abs(qx)<2016)&(abs(qy)<1512))
        assert coverage>.95 and abs(qx[1512,2016])>16
        assert .025*.002*f<.2 and .12*.066*f>8
        print('PASS 12 MP drift, axis signs, rolling reference, 8 Hz peak error px',f,error.max(),'coverage',coverage)
    # A reproducible subpixel scene with 12% transient lights. Recover
    # residual translation on an analytic background with Huber IRLS.
    y,x = np.mgrid[:64,:64]*5.3
    def field(x,y): return .4+.12*np.sin(.32*x)+.09*np.cos(.41*y)+.11*np.cos(.24*(x+y))
    dx = (field(x+1,y)-field(x-1,y))*.5
    dy = (field(x,y+1)-field(x,y-1))*.5
    J = np.column_stack((dx.ravel(),dy.ravel()))
    drift = np.array([.77,-.46])
    shift = np.zeros(2)
    for _ in range(3):
        err = field(x+shift[0]-drift[0],y+shift[1]-drift[1])-field(x,y)
        err[:7] += .6
        w = np.minimum(1,.06/np.maximum(abs(err.ravel()),1e-6))
        shift -= np.linalg.solve((J.T*w)@J,(J.T*w)@err.ravel())
    assert np.linalg.norm(shift-drift)<.05
    print('PASS subpixel residual simulation with transient lights',np.linalg.norm(shift-drift))


def registration():
    """Replay the five-level projective fit on a rendered 420f luma pair."""
    dim = np.array([W,H])
    def scene(x,y):
        value = .45+.13*np.sin(.21*x)+.09*np.cos(.19*y)+.11*np.cos(.24*(x+y))
        value += .07*np.cos(.014*x+.024*y)+.06*np.sin(.036*x-.04*y)
        return np.rint(value.clip(0,1)*255).astype('f')/255
    def pyramid(a):
        h,w = a.shape
        a = a.reshape(h//2,2,w//2,2).mean((1,3)).astype('e').astype('f')
        levels = [a]
        for _ in range(4):
            for axis in (1,0):
                pad = [(0,0)]*2
                pad[axis] = (2,2)
                src = np.pad(a,pad,mode='edge')
                coords = np.arange(0,a.shape[axis],2)
                a = sum(weight*src.take(coords+i,axis) for i,weight in enumerate([1,4,6,4,1]))/16
            a = a.astype('e').astype('f')
            levels.append(a)
        return levels
    def project(h,p):
        a = p@h[:,:2].T+h[:,2]
        return a[:,:2]/a[:,2:]
    def read(img,q):
        x,y = np.clip(q,0,np.array(img.shape[::-1])-1.001).T
        i,j = x.astype(int),y.astype(int)
        x,y = x-i,y-j
        return (1-y)*((1-x)*img[j,i]+x*img[j,i+1])+y*((1-x)*img[j+1,i]+x*img[j+1,i+1])
    x,y = np.arange(W,dtype='f')[None,:],np.arange(H,dtype='f')[:,None]
    refs = pyramid(scene(x,y))
    grid = np.indices((64,64))[::-1].reshape(2,-1).T
    scale = np.array([[W/2,0,W/2-.5],[0,H/2,H/2-.5],[0,0,1.]])
    for f in [2980.,1485.]:
        k = np.array([[f,0,W/2],[0,f,H/2],[0,0,1.]])
        c,s = np.cos(.018),np.sin(.018)
        prior = k@np.array([[c,0,s],[0,1,0],[-s,0,c]])@np.linalg.inv(k)
        true = prior@np.array([[1.,0,.77],[0,1.,-.46],[0,0,1.]])
        inv = np.linalg.inv(true)
        z = inv[2,0]*x+inv[2,2]
        cur = scene((inv[0,0]*x+inv[0,2])/z,(inv[1,0]*x+y+inv[1,2])/z)
        cur[300:1200,800:1600] = .98
        images = pyramid(cur)
        correction = np.eye(3)
        for i in range(4,-1,-1):
            ref = refs[i]
            level = np.array(ref.shape[::-1])
            step = 2**(i+1)
            at = np.rint((grid+.5)*(level-4)/64).astype(int)+1
            a,b = at.T
            uv = 2*(at*step+1)/dim-1
            u,v = uv.T
            dx = (ref[b,a+1]-ref[b,a-1])*W*(.25/step)
            dy = (ref[b+1,a]-ref[b-1,a])*H*(.25/step)
            r = dx*u+dy*v
            jac = np.stack([dx,dy,dx*v,dy*u,dx*u+r,dy*v+r,-r*u,-r*v],axis=1)
            best,loss = correction,np.inf
            def coords(matrix):
                return (project(prior@scale@matrix,uv)-.5)/step
            def valid(q):
                return np.all((q>=1)&(q<=level-2),axis=1)
            for j in range(4):
                q = coords(correction)
                err = read(images[i],q)-ref[b,a]
                w = np.minimum(1,.06/np.maximum(abs(err),1e-6))*valid(q)
                score = (w@err**2)/max(1,w.sum())
                if w.sum()<128 or score>loss*1.001:
                    correction = best
                    continue
                if score<=loss: best,loss = correction,score
                if j==3: break
                rhs = np.linalg.solve((jac.T*w)@jac,(jac.T*w)@err)
                p,t,h,g,ex,ey,m,n = rhs
                inc = [[1+ex,h,p],[g,1+ey,t],[m,n,1-ex-ey]]
                correction = correction@np.linalg.inv(inc)
                correction /= np.cbrt(np.linalg.det(correction))
            correction = best
        q = coords(correction)
        grad = np.hypot(dx/W,dy/H)*step
        mask = valid(q)&(grad>=.015)
        def score_px(sample):
            return np.minimum(4,abs(sample-ref[b,a])[mask]/grad[mask]).mean()
        pre,post = score_px(images[0][b,a]),score_px(read(images[0],q))
        miss = np.linalg.norm(project(true@scale,uv)-project(prior@scale@correction,uv),axis=1)
        p95 = np.percentile(miss,95)
        print('5-level 8-DOF model, f / pre / post / geometric p95 px',f,pre,post,p95)
        assert valid(q).mean()>.95 and post<1 and pre>post and p95<.25


def pyramid():
    rng = np.random.default_rng(15)
    taps = [1,4,6,4,1]
    for level in range(2,6):
        h,w = (H+(1<<level)-1)>>level,W>>level
        src = rng.normal(size=((H+(1<<(level-1))-1)>>(level-1),2*w)).astype('f')
        y,x = np.arange(h)[:,None]*2,np.arange(w)[None,:]*2
        ref = np.zeros((h,w),'f')
        for j,v in enumerate(taps):
            row = sum(a*src[(y+j-2).clip(0,len(src)-1),(x+i-2).clip(0,2*w-1)] for i,a in enumerate(taps))
            ref += row*v
        tiled = np.empty_like(ref)
        for top in range(0,h,16):
            for left in range(0,w,16):
                tile = src[(2*top+np.arange(35)[:,None]-2).clip(0,len(src)-1),
                           (2*left+np.arange(35)-2).clip(0,2*w-1)]
                row = sum(a*tile[:,i:i+32:2] for i,a in enumerate(taps))
                out = sum(a*row[i:i+32:2] for i,a in enumerate(taps))
                dest = tiled[top:top+16,left:left+16]
                dest[:] = out[:dest.shape[0],:dest.shape[1]]
        assert np.array_equal(tiled,ref)
    print('PASS exact 12 MP binomial L2-L5 including partial groups, 6400 -> 1225 reads per full TG')


def optics(api):
    api.process.argtypes = [ptr,ptr]+[ct.c_int]*3+[ct.c_float]*6+[ct.c_int]
    def process(raw,mode,red=3,shot=.000441226,offset=1.04556e-6,limit=.01677):
        out = np.empty((*raw.shape,3),'f')
        api.process(raw,out,raw.shape[1],raw.shape[0],red,1,offset,shot,2.04,1.95,limit,mode)
        return out
    def parity(a):
        u = np.stack((a[::2,::2],a[1::2,1::2]))
        v = np.stack((a[::2,1::2],a[1::2,::2]))
        return 100*(u.mean(dtype=float)/v.mean(dtype=float)-1),v.std()/u.std()
    y,x = np.ogrid[:H,:W]
    gain = np.array([2.04,1,1,1.95],'f')[((y%2)*2+x%2)^3]
    noise = np.random.default_rng(15).standard_normal((H,W),dtype='f')
    raw = .00085 + noise*np.sqrt(gain*gain*1.04556e-6+.000441226*gain*.00085)
    def scores(out):
        g = out[...,1]
        return (*parity(g),parity(np.maximum(0,g))[0],np.array([hp(out[...,k]-g) for k in [0,2]]))
    before,after = [scores(process(raw,m)) for m in (2,4)]
    print('12 MP signed G bias %, SD ratio, rectified bias %, RG/BG axial',before,after)
    assert abs(after[0])<.11 and abs(after[1]-1)<.01 and abs(after[2])<.11
    assert abs(before[2])>2 and (after[3]<=before[3]*1.001).all()
    edge = np.where(np.arange(64)[None,:]>np.arange(64)[:,None]//2+15,.75,.01).astype('f')
    assert abs(process(edge,4)[6:-6,6:-6]-edge[6:-6,6:-6,None]).max()<1e-5
    api.reconstructCFA.argtypes = api.reconstruct.argtypes+[ct.c_uint]
    for red,safe,clip in [(3,.78353,.83354),(0,.82453,.87716)]:
        patches = np.array([[.62,clip,.72],[.36,.64,safe-.002],[safe,.53,.35],
                            [clip+.01]*3,[.34,safe,.47],[clip+.01,clip+.01,.52]])
        for spacing in [15,45]:
            # 16 rows extend the constant vertical pattern for the SIMD shim.
            w = 80 if spacing==15 else 256
            y,x = np.ogrid[:16,:w]
            site = ((y%2)*2+x%2)^red
            code = patches[np.minimum(5,(x+spacing//2)//spacing),np.array([0,1,1,2])[site]]
            words = np.rint(4*(528+3567*code)).astype('uint16')
            def prep():
                out = np.empty(words.shape,'f')
                api.reconstructCFA(words,out,w,16,2.04,1.95,red)
                return out
            a = prep()
            words[:,abs(np.arange(w)-4*spacing)<=spacing//2] = 2112
            b = prep()
            centers = spacing*np.arange(6)
            if spacing==45:
                # Compare the complete signed linear halo before the nonlinear
                # demosaic, then exercise the production demosaic at its centers.
                for i,c in enumerate(centers):
                    region = slice(max(0,c-5),c+6)
                    assert np.array_equal(b[:,region],a[:,region] if i!=4 else np.zeros_like(a[:,region]))
            single = process(a,2,red,0,0,.001875)[0,centers]
            combined = 3*process((a+2*b)/3,2,red,0,0,.001875)[0,centers]
            err = abs(combined-single*np.array([3,3,3,3,1,3])[:,None])
            print('CFA',red,'spacing',spacing,'max transient error',err.max())
            if spacing==45: assert err.max()<.001
            else: assert err[-1].max()>.05


if __name__=='__main__':
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        vectors(folder)
        timing()
        motion()
        registration()
        pyramid()
        api = compile_shaders(folder)
        try:
            optics(api)
        finally:
            if os.name=='nt':
                import _ctypes
                _ctypes.FreeLibrary(api._handle)
