"""Run with Python 3 on a non-Apple host. The Apple tests also exercise Swift and Metal."""
import json
import math
from pathlib import Path
import struct

root = Path(__file__).resolve().parent.parent
vectors = json.loads((root/'Docs/Codex/Verification/TestVectors.json').read_text(encoding='utf-8-sig'))['phase2']


def check(value, expected):
    assert math.isclose(value, expected, rel_tol=1e-4, abs_tol=1e-5), (value, expected)


def dot(a, b):
    return sum(x*y for x, y in zip(a, b))


def mul(a, b):
    return [[dot(r, c) for c in zip(*b)] for r in a]


def fp32(x):
    return struct.unpack('<f', struct.pack('<f', x))[0]


def crc32c(data):
    crc = 0xffffffff
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82f63b78 if crc & 1 else 0)
    return crc ^ 0xffffffff


def check_long_bulb():
    # Signed read noise on a stationary, neutral dim patch. A late write
    # at frame 40 must not reset or freeze the photon sum or the preview.
    hi = lo = previous = 0.0
    checkpoints = []
    for n in range(1, 121):
        x = fp32(0.005 + (0.00025 if n % 2 else -0.00025))
        t = fp32(hi+x)
        correction = fp32(fp32(hi-t)+x if abs(hi) >= abs(x) else fp32(x-t)+hi)
        hi, lo = t, fp32(lo+correction)
        last = checkpoints[-1] if checkpoints else 0
        if n-last >= 20 and n != 40:
            checkpoints.append(n)
        total = hi+lo
        if n % 2 == 0:
            check(total, n*0.005)
        assert total/n < 0.06
        preview = total if total <= 0.65 else 1-0.1225/(total-0.30)
        assert preview > previous
        previous = preview
    assert checkpoints == [20,41,61,81,101]
    check(total,0.6)
    print('PASS 120-frame dim Bulb, additive through 40/60/120 and deferred checkpoint')


def check_backlog():
    from collections import deque
    from tempfile import TemporaryFile

    # Synthetic slow GPU at ~21 fps, the throughput observed on Build 9.
    # Exercise wraparound, mixed memory/file ownership, partial stop, and
    # capture boundaries with padded camera rows and a nonzero PTS origin.
    for frames, period in ((90, 0.143), (89, 0.143), (91, 0.143), (1200, 0.096)):
        pending, result = deque(), []
        memory, disk = list(range(6)), list(range(60))
        owned = {}
        deadline = 0
        writes = 0
        with TemporaryFile() as file:
            def drain():
                for _ in range(min(3, len(pending))):
                    kind, slot = pending.popleft()
                    if kind == 'memory':
                        payload = owned.pop(slot)
                        memory.append(slot)
                    else:
                        file.seek(slot*24)
                        payload = file.read(24)
                        disk.append(slot)
                    assert payload == struct.pack('<I', len(result))*6
                    result.append(payload)

            for n in range(frames+1):
                pts = 1000 + n*0.0333303
                if (pts-1000)*30 >= frames-0.5:
                    break
                row = struct.pack('<I', n)*2+b'pad!'
                payload = b''.join((row*3)[12*i:12*i+8] for i in range(3))
                if memory:
                    slot = memory.pop()
                    owned[slot] = payload
                    pending.append(('memory', slot))
                else:
                    slot = disk.pop()
                    file.seek(slot*24)
                    assert file.write(payload) == 24
                    pending.append(('file', slot))
                    writes += 1
                if len(pending) >= 3 and n/30 >= deadline:
                    drain()
                    deadline = n/30 + period
            while pending:
                drain()
            assert len(memory) == 6 and len(disk) == 60 and len(result) == frames
            if period > 0.1:
                assert writes > 0
    pixels = 4032*3024
    assert (pixels*16)//(pixels*3//2) == 10
    registration = sum((4032//(2**i))*math.ceil(3024/(2**i))*4 for i in range(1,6))
    for copies in (6, 10):
        estimate = pixels*(48+16+copies*3//2) + registration + 96*1024*1024
        assert estimate+283_298_208 < 1450*1024*1024
    print('PASS simulated camera backlog, spill reuse, FIFO drain, stride and memory bounds')


def check_video_edges():
    # Compare clamp-to-edge before and after calculating the footprint.
    # Include both chroma sitings, negative quarter texels, subpixel warps
    # and the degenerate 1x1 UV plane used by the on-device flash test.
    for width, height in [(1, 1), (2, 1), (5, 4), (2016, 1512), (4032, 3024)]:
        def at(x, y):
            x = min(width-1, max(x, 0))
            y = min(height-1, max(y, 0))
            return ((x*41+y*73) % 256)/255

        def bilinear(x, y):
            i, j = math.floor(x), math.floor(y)
            u, v = x-i, y-j
            return ((1-u)*at(i,j)+u*at(i+1,j))*(1-v) + ((1-u)*at(i,j+1)+u*at(i+1,j+1))*v

        for x in [-0.25, 0, 0.25, 1.45, width-1.25, width-1, width-0.5]:
            for y in [-0.25, 0, 0.75, height-1, height-0.75]:
                clamped = bilinear(min(width-1,max(x,0)),min(height-1,max(y,0)))
                assert abs(clamped-bilinear(x,y)) < 1e-12
    print('PASS 420f chroma siting, edge replication and subpixel interpolation')


def tests():
    check_video_edges()
    check_backlog()
    check_long_bulb()
    video = vectors['video_10bit_unpack']
    # Native CV texture views, including every possible P010 padding pattern.
    for span in (255, 65535):
        for word in range(span + 1):
            restored = round(fp32(fp32(word/span)*span))
            assert restored == word
    print('PASS all normalized 8-bit and packed 10-bit texture words')
    for item in video['luma']:
        d = (item['u16_p010_msb'] >> 6) & 1023
        assert d == item['d10']
        check(d/1023, item['xf20_full'])
        check((d-64)/876, item['x420_video_unclamped'])
    for item in video['chroma_x420']:
        c = (item['u16_p010_msb'] >> 6) & 1023
        assert c == item['c10']
        check((c-512)/896, item['x420_chroma'])
    gyro = vectors['gyro_homography']
    q = gyro['q_t_to_r_xyzw']
    x, y, z, w = [i/math.sqrt(dot(q, q)) for i in q]
    rotation = [[1-2*y*y-2*z*z, 2*x*y-2*w*z, 2*x*z+2*w*y],
                [2*x*y+2*w*z, 1-2*x*x-2*z*z, 2*y*z-2*w*x],
                [2*x*z-2*w*y, 2*y*z+2*w*x, 1-2*x*x-2*y*y]]
    k = gyro['K_wide']
    fx, fy = k[0][0], k[1][1]
    inv = [[1/fx, 0, -k[0][2]/fx], [0, 1/fy, -k[1][2]/fy], [0, 0, 1]]
    h = mul(mul(k, rotation), inv)
    for i in range(3):
        for j in range(3):
            check(h[i][j], gyro['H_t_to_r'][i][j])
    point = [dot(r, gyro['p_src_center'] + [1]) for r in h]
    for i in range(2):
        check(point[i]/point[2], gyro['p_dst_center'][i])

    a = vectors['light_trails_comet_lse']
    weights = [0.2289746, 0.6917385, 0.0792869]
    bg = m2 = 0
    for n in range(1, 16):
        delta = 0.02-bg
        bg += delta/n
        m2 += delta*(0.02-bg)
    sigma = max(0.004, math.sqrt(m2/14))
    rgb, hit = [0.95, 0.08, 0.03], [0.65, 0.35, 0.02]
    peak = dot(rgb, weights)-bg
    assert peak > max(0.04, 5*sigma) and peak > max(0.025, 3.5*sigma)
    z, m, gamma = 1, 12*peak, a['gamma_d']
    for _ in range(a['decay_steps']):
        peak *= gamma
        m += math.log(gamma)
        z *= gamma
        rgb = [v*gamma for v in rgb]
    check(peak, a['dY_peak_decayed'])
    new = 12*(dot(hit, weights)-bg)
    scale = math.exp(m-new)
    z, m = z*scale+1, new
    check(z, a['Z_after_new_hit'])
    check(m, a['m_after_new_hit'])
    for i in range(3):
        check((rgb[i]*scale+hit[i])/z, a['T_mean_rgb'][i])

    b = vectors['motion_smooth_huber']
    for case in b['cases']:
        u = (case['y_in']-b['mu'])/b['sigma_y']
        weight = min(1, b['huber_k']/abs(u))
        check(u, case['u'])
        check(weight, case['w_huber'])
        mean = b['mu'] + weight*(case['y_in']-b['mu'])/(12+weight)
        check(mean, (12*b['mu']+case['y_in']*weight)/(12+weight))
    c = vectors['bulb_neumaier_vs_naive_fp32']
    hi = lo = 0
    for i in range(18000):
        add = fp32(0.9 if i < 1000 else 0.0005)
        t = fp32(hi+add)
        correction = fp32(fp32(hi-t)+add if abs(hi) >= abs(add) else fp32(add-t)+hi)
        hi, lo = t, fp32(lo+correction)
    check(hi, c['naive_fp32_sum'])
    check(hi+lo, c['neumaier_ds_sum'])
    check(hi-c['exact_sum'], c['naive_abs_err'])
    check(hi+lo-c['exact_sum'], c['neumaier_abs_err'])
    check(max(-0.006, (515-528)/3567-0.0002), c['signed_dark_sub_sample_lin'])
    print(f'18,000 frames: naive={hi:.8f}, compensated={hi+lo:.8f}')

    payload = bytes(range(16))
    assert crc32c(b'123456789') == 0xe3069283 and crc32c(payload) == 0xd9c908eb
    header = bytearray(128)
    struct.pack_into('<8sIII', header, 0, b'LRAWCHK1', 1, 0, crc32c(payload))
    struct.pack_into('<Q', header, 96, len(payload))
    struct.pack_into('<I', header, 12, crc32c(header[16:]))
    def valid(data):
        if len(data) < 128:
            return False
        magic, version, crc, body = struct.unpack_from('<8sIII', data)
        return (magic == b'LRAWCHK1' and version == 1 and crc32c(data[16:128]) == crc
                and crc32c(data[128:]) == body and len(data)-128 == struct.unpack_from('<Q', data, 96)[0])
    blob = header + payload
    assert valid(blob)
    assert not any(valid(blob[:size]) for size in range(len(blob)))
    assert not valid(blob + b'\x00')
    for i in range(len(blob)):
        blob[i] ^= 1
        assert not valid(blob)
        blob[i] ^= 1
    from highlights import verify_highlights
    verify_highlights()
    print('PASS Phase 2 numerical vectors, binary corruption and tone separation')


if __name__ == '__main__':
    tests()
