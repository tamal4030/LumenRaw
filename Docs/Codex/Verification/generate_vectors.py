#!/usr/bin/env python3
"""
generate_vectors.py — Computes exact IEEE-754 golden numerical test vectors
for LumenRaw Phases 2, 3, and 4 directly from the canonical blueprint equations.
Run: python generate_vectors.py -> writes TestVectors.json alongside this script.
"""
import json, math, struct, pathlib

OUT = pathlib.Path(__file__).with_name("TestVectors.json")

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def r6(x):
    return round(float(x), 8)

def mat3_mul_vec(M, v):
    return [sum(M[r][c] * v[c] for c in range(3)) for r in range(3)]

def mat3_mul(A, B):
    return [[sum(A[r][k] * B[k][c] for k in range(3)) for c in range(3)] for r in range(3)]

def mat3_inv(M):
    a,b,c = M[0]; d,e,f = M[1]; g,h,i = M[2]
    det = a*(e*i - f*h) - b*(d*i - f*g) + c*(d*h - e*g)
    return [
        [(e*i - f*h)/det, (c*h - b*i)/det, (b*f - c*e)/det],
        [(f*g - d*i)/det, (a*i - c*g)/det, (c*d - a*f)/det],
        [(d*h - e*g)/det, (b*g - a*h)/det, (a*e - b*d)/det],
    ]

def quat_to_R(qx, qy, qz, qw):
    n = math.sqrt(qx*qx + qy*qy + qz*qz + qw*qw)
    x, y, z, w = qx/n, qy/n, qz/n, qw/n
    return [
        [1 - 2*(y*y + z*z), 2*(x*y - z*w),     2*(x*z + y*w)],
        [2*(x*y + z*w),     1 - 2*(x*x + z*z), 2*(y*z - x*w)],
        [2*(x*z - y*w),     2*(y*z + x*w),     1 - 2*(x*x + y*y)],
    ]

def smoothstep(e0, e1, x):
    t = max(0.0, min(1.0, (x - e0) / (e1 - e0)))
    return t * t * (3.0 - 2.0 * t)

def encode_tmap_iso21496(base_h, alt_h, channels, use_base_cs=True, include_tmap_v0=True, den=65536):
    assert len(channels) in (1, 3)
    buf = bytearray()
    if include_tmap_v0:
        buf.append(0)  # tmap_version
    buf += struct.pack(">HH", 0, 0)  # minimum_version, writer_version
    flags = (0x80 if len(channels) == 3 else 0x00) | (0x40 if use_base_cs else 0x00)
    buf.append(flags)
    buf += struct.pack(">II", max(0, round(base_h * 1)), 1)
    buf += struct.pack(">II", max(0, round(alt_h * den)), den)
    for ch in channels:
        buf += struct.pack(">iI", round(ch["min"] * den), den)
        buf += struct.pack(">iI", round(ch["max"] * den), den)
        buf += struct.pack(">II", max(1, round(ch["gamma"] * den)), den)
        buf += struct.pack(">iI", max(0, round(ch["baseOffset"] * den)), den)
        buf += struct.pack(">iI", max(0, round(ch["altOffset"] * den)), den)
    return bytes(buf)

# ---------------------------------------------------------------------------
# Phase 2 Vectors
# ---------------------------------------------------------------------------
def build_phase2():
    # 1. xf20 (full-range 10-bit) and x420 (video-range 10-bit) P010 MSB >> 6 unpack
    y_samples = [0, 64, 512, 940, 1019, 1023]
    c_samples = [0, 64, 512, 960, 1023]
    xf20_x420 = []
    for d10 in y_samples:
        u16_msb = d10 << 6
        unpacked = (u16_msb >> 6) & 0x03FF
        assert unpacked == d10
        xf20_norm = d10 / 1023.0
        x420_norm = (d10 - 64.0) / 876.0  # preserve super-whites 941..1019!
        xf20_x420.append({
            "d10": d10, "u16_p010_msb": u16_msb,
            "xf20_full": r6(xf20_norm),
            "x420_video_unclamped": r6(x420_norm),
        })
    chroma_x420 = [
        {"c10": c10, "u16_p010_msb": c10 << 6, "x420_chroma": r6((c10 - 512.0) / 896.0)}
        for c10 in c_samples
    ]

    # 2. Quaternion -> rotational homography H_{t->r} = K_r * R * K_t^{-1}
    # 2 deg yaw around Y + 0.5 deg pitch around X
    ang_y = math.radians(2.0)
    ang_x = math.radians(0.5)
    qy = (0.0, math.sin(ang_y/2), 0.0, math.cos(ang_y/2))
    qx = (math.sin(ang_x/2), 0.0, 0.0, math.cos(ang_x/2))
    # q = qy * qx
    def qmul(a, b):
        ax,ay,az,aw = a; bx,by,bz,bw = b
        return (
            aw*bx + ax*bw + ay*bz - az*by,
            aw*by - ax*bz + ay*bw + az*bx,
            aw*bz + ax*by - ay*bx + az*bw,
            aw*bw - ax*bx - ay*by - az*bz,
        )
    q_tr = qmul(qy, qx)
    R = quat_to_R(*q_tr)
    K = [[2980.0, 0.0, 2016.0], [0.0, 2980.0, 1512.0], [0.0, 0.0, 1.0]]
    H = mat3_mul(mat3_mul(K, R), mat3_inv(K))
    p_src = [2016.0, 1512.0, 1.0]
    p_h = mat3_mul_vec(H, p_src)
    p_dst = [p_h[0]/p_h[2], p_h[1]/p_h[2]]

    # 3. Light Trails gated LSE + comet decay (m += ln(gamma_d) bug-fix verification!)
    wY = (0.2289746, 0.6917385, 0.0792869)  # Display P3
    beta = 12.0
    fps = 30.0
    tau_half = 4.0
    gamma_d = 2.0 ** (-1.0 / (fps * tau_half))
    B = [0.02, 0.02, 0.02]
    Y_B = sum(wY[i]*B[i] for i in range(3))
    # Frame 0: bright red taillight hit
    I1 = [0.95, 0.08, 0.03]
    dY1 = sum(wY[i]*I1[i] for i in range(3)) - Y_B
    z1 = beta * dY1
    T_sum, Z, m, dY_peak = list(I1), 1.0, z1, dY1
    # Apply 60 frames of comet decay (2.0 s = half-life/2 -> factor = sqrt(0.5))
    decay_steps = 60
    for _ in range(decay_steps):
        # Decay the log anchor once. Z and T_sum are normalized by exp(m).
        dY_peak *= gamma_d
        m += math.log(gamma_d)
    # Frame 61: new dimmer amber streak hits
    I2 = [0.65, 0.35, 0.02]
    dY2 = sum(wY[i]*I2[i] for i in range(3)) - Y_B
    z2 = beta * dY2
    if z2 > m:
        a = math.exp(m - z2)
        T_sum = [T_sum[i]*a + I2[i] for i in range(3)]
        Z = Z*a + 1.0
        m = z2
    else:
        a = math.exp(z2 - m)
        T_sum = [T_sum[i] + a*I2[i] for i in range(3)]
        Z = Z + a
    T_mean = [v / Z for v in T_sum]

    # 4. Motion Smooth (Virtual ND) Welford mean + Huber outlier weights
    huber_k = 1.345
    sigma_y = 0.02
    mu = 0.25
    huber_cases = []
    for y_in in [0.255, 0.275, 0.35, 0.80]:
        u = (y_in - mu) / sigma_y
        w = 1.0 if abs(u) <= huber_k else huber_k / abs(u)
        huber_cases.append({"y_in": y_in, "u": r6(u), "w_huber": r6(w)})

    # 5. Low-Light Bulb signed Neumaier double-single + dark-frame subtraction
    # Simulate adding tiny signal 0.0005 into large sum 18000.0 (fp32 naive loses 100%!)
    def f32(x):
        return struct.unpack("<f", struct.pack("<f", x))[0]
    def neumaier_f32(hi, lo, x):
        s = f32(hi); x = f32(x)
        t = f32(s + x)
        c = f32(lo + (f32(f32(s - t) + x) if abs(s) >= abs(x) else f32(f32(x - t) + s)))
        return t, c
    naive = f32(0.0)
    hi, lo = f32(0.0), f32(0.0)
    for _ in range(1000):
        naive = f32(naive + f32(0.90))
        hi, lo = neumaier_f32(hi, lo, 0.90)
    for _ in range(17000):
        naive = f32(naive + f32(0.0005))
        hi, lo = neumaier_f32(hi, lo, 0.0005)
    exact_sum = 1000 * 0.90 + 17000 * 0.0005
    # Signed dark-subtracted pixel (no premature clamp at 0!)
    raw_dn_dark_case = 515.0  # slightly below blackLevel 528 due to read noise
    black_level = 528.0
    white_span = 4095.0 - 528.0
    dark_rate = 0.0002
    t_exp = 1.0
    lin_signed = (raw_dn_dark_case - black_level) / white_span - dark_rate * t_exp

    return {
        "video_10bit_unpack": {"luma": xf20_x420, "chroma_x420": chroma_x420},
        "gyro_homography": {
            "q_t_to_r_xyzw": [r6(v) for v in q_tr],
            "K_wide": K,
            "H_t_to_r": [[r6(v) for v in row] for row in H],
            "p_src_center": [2016.0, 1512.0],
            "p_dst_center": [r6(v) for v in p_dst],
        },
        "light_trails_comet_lse": {
            "gamma_d": r6(gamma_d),
            "decay_steps": decay_steps,
            "Z_after_new_hit": r6(Z),
            "m_after_new_hit": r6(m),
            "dY_peak_decayed": r6(dY_peak),
            "T_mean_rgb": [r6(v) for v in T_mean],
        },
        "motion_smooth_huber": {
            "mu": mu, "sigma_y": sigma_y, "huber_k": huber_k, "cases": huber_cases,
        },
        "bulb_neumaier_vs_naive_fp32": {
            "exact_sum": r6(exact_sum),
            "naive_fp32_sum": r6(naive),
            "naive_abs_err": r6(naive - exact_sum),
            "neumaier_ds_sum": r6(float(hi) + float(lo)),
            "neumaier_abs_err": r6((float(hi) + float(lo)) - exact_sum),
            "signed_dark_sub_sample_lin": r6(lin_signed),
        },
    }

# ---------------------------------------------------------------------------
# Phase 3 Vectors
# ---------------------------------------------------------------------------
def build_phase3():
    # 1. Post-BL clip ceilings & Hermite saturation taper
    B, W = 528.0, 4095.0
    span = W - B
    clip_wide = (0.855 * W - B) / span
    clip_uw = (0.893 * W - B) / span
    csafe_wide = 0.94 * clip_wide
    csafe_uw = 0.94 * clip_uw
    t_lo_w, t_hi_w = 0.88 * clip_wide, 0.97 * clip_wide
    hermite_samples = []
    for y in [0.70, t_lo_w, 0.5*(t_lo_w + t_hi_w), t_hi_w, 0.85]:
        t = max(0.0, min(1.0, (y - t_lo_w) / (t_hi_w - t_lo_w)))
        m = 1.0 - t*t*(3.0 - 2.0*t)
        hermite_samples.append({"y": r6(y), "m_sat": r6(m)})

    # 2. Granados BLUE/IRLS radiance merge & Track 6 §2.6 Highlight L=3.0 SNR check
    S0, O0 = 2.0e-4, 1.0e-6
    e_rels = [0.0625, 0.25, 1.0, 4.0]  # -4, -2, 0, +2 EV
    def merge_zone(L_true, y_clip):
        t_lo, t_hi = 0.88 * y_clip, 0.97 * y_clip
        ms, ws, vars_L = [], [], []
        for er in e_rels:
            y = er * L_true
            t = max(0.0, min(1.0, (y - t_lo) / (t_hi - t_lo)))
            m = 1.0 - t*t*(3.0 - 2.0*t)
            var_y = S0 * max(y, 0.0) + O0
            w = (er * er) / var_y
            ms.append(m); ws.append(w); vars_L.append(1.0 / w)
        # BLUE
        num_v = sum((m*w)**2 * v for m, w, v in zip(ms, ws, vars_L))
        den = sum(m*w for m, w in zip(ms, ws))
        sig_blue = math.sqrt(num_v) / den
        # Unweighted masked (w_i = 1, L = sum(m_i * L_i) / sum(m_i)) — matches Track 6 §2.6
        unw_num = sum((m * 1.0)**2 * v for m, v in zip(ms, vars_L))
        unw_den = sum(ms)
        sig_unw = math.sqrt(unw_num) / unw_den
        # Exposure-proportional masked (w_i = e_rel)
        ew_num = sum((m * er)**2 * v for m, er, v in zip(ms, e_rels, vars_L))
        ew_den = sum(m * er for m, er in zip(ms, e_rels))
        sig_ew = math.sqrt(ew_num) / ew_den
        return {
            "L_true": L_true,
            "weights": [r6(w) for w in ws],
            "masks": [r6(m) for m in ms],
            "sigma_blue": r6(sig_blue), "snr_blue": round(L_true/sig_blue, 2),
            "sigma_exp_wt": r6(sig_ew), "snr_exp_wt": round(L_true/sig_ew, 2),
            "sigma_unweighted": r6(sig_unw), "snr_unweighted": round(L_true/sig_unw, 2),
            "blue_gain_vs_unwt_dB": round(20.0*math.log10(sig_unw/sig_blue), 2),
        }

    # 3. Wiener shrinkage weight (c_d = 4.0)
    sigma_freq_sq = 1.0
    c_d = 4.0
    wiener_cases = []
    for ratio in [0.0, 0.5, 1.0, 4.0, 16.0]:
        d_sq = ratio * sigma_freq_sq
        A_i = d_sq / (d_sq + c_d * sigma_freq_sq)
        wiener_cases.append({"d_sq_over_sigma_sq": ratio, "A_i": r6(A_i), "alt_weight_1_minus_A": r6(1.0 - A_i)})

    # 4. Oklab M1 & M1^{-1} roundtrip check (Track 7)
    M1 = [
        [0.8189330101, 0.3618667424, -0.1288597137],
        [0.0329845436, 0.9293118715,  0.0361456387],
        [0.0482003018, 0.2643662691,  0.6338517070],
    ]
    M1_inv = [
        [ 1.22701385, -0.55779998,  0.28125615],
        [-0.04058018,  1.11225687, -0.07167668],
        [-0.07638128, -0.42148198,  1.58616322],
    ]
    prod = mat3_mul(M1, M1_inv)
    max_id_err = max(abs(prod[r][c] - (1.0 if r == c else 0.0)) for r in range(3) for c in range(3))

    # P3 -> LMS -> Oklab on D65 white and vivid red (1, 0.1, 0.05)
    M_P3_LMS = [
        [0.4813798544, 0.4621183697, 0.0565017758],
        [0.2288319449, 0.6532168128, 0.1179512422],
        [0.0839457557, 0.2241652689, 0.6918889754],
    ]
    M2 = [
        [ 0.2104542553,  0.7936177850, -0.0040720468],
        [ 1.9779984951, -2.4285922050,  0.4505937099],
        [ 0.0259040371,  0.7827717662, -0.8086757660],
    ]
    def p3_to_oklab(rgb):
        lms = mat3_mul_vec(M_P3_LMS, rgb)
        lmsp = [math.copysign(abs(v)**(1.0/3.0), v) for v in lms]
        return mat3_mul_vec(M2, lmsp)

    # 5. Blender 4.0 AgX default contrast 6th-order polynomial + Display P3 inset/outset
    def agx_poly(x):
        x2 = x*x; x4 = x2*x2
        return (15.5*x4*x2 - 40.14*x4*x + 31.96*x4 - 6.868*x2*x + 0.4298*x2 + 0.1191*x - 0.00232)
    mInP3 = [
        [0.65004666, 0.26055623, 0.08939712],
        [0.13821494, 0.74597705, 0.11580801],
        [0.08688372, 0.10883095, 0.80428533],
    ]
    mOutP3 = [
        [ 1.67329535, -0.56927626, -0.10401909],
        [-0.28801743,  1.46727504, -0.17925761],
        [-0.14178664, -0.13704601,  1.27883265],
    ]
    def agx_p3(rgb, power=1.18, sat=1.22):
        v = mat3_mul_vec(mInP3, [max(c, 0.0) for c in rgb])
        minEV, maxEV = -12.4739312, 4.0260688
        v = [max(minEV, min(maxEV, math.log2(max(c, 1e-10)))) for c in v]
        v = [(c - minEV)/(maxEV - minEV) for c in v]
        v = [max(0.0, min(1.0, agx_poly(c))) for c in v]
        v = [c**power for c in v]
        luma = 0.2627002*v[0] + 0.6779981*v[1] + 0.0593017*v[2]
        v = [max(0.0, luma + sat*(c - luma)) for c in v]
        v = mat3_mul_vec(mOutP3, v)
        return [max(0.0, c)**2.2 for c in v]

    # 6. Local Laplacian remapping curve samples (Natural preset)
    def llf_remap(i, g, alpha=0.85, beta=0.42, sigma_r=2.0):
        d = i - g
        ad = abs(d)
        sgn = 1.0 if d >= 0 else -1.0
        if ad <= sigma_r:
            return g + sgn * sigma_r * ((ad / sigma_r) ** alpha)
        return g + sgn * (beta * (ad - sigma_r) + sigma_r)
    llf_samples = [{"i_ev": i_ev, "g_ev": 0.0, "r_ev": r6(llf_remap(i_ev, 0.0))}
                   for i_ev in [-8.0, -4.0, -2.0, -0.5, 0.0, 0.5, 2.0, 4.0, 8.0]]

    # 7. ISO 21496-1 `tmap` binary payloads (62 B 1-ch, 142 B 3-ch; 61/141 B bare)
    ch1 = [{"min": 0.0, "max": 3.0, "gamma": 1.0, "baseOffset": 1/64, "altOffset": 1/64}]
    ch3 = [
        {"min": 0.0, "max": 3.0, "gamma": 1.0, "baseOffset": 1/64, "altOffset": 1/64},
        {"min": 0.0, "max": 2.75, "gamma": 1.0, "baseOffset": 1/64, "altOffset": 1/64},
        {"min": 0.0, "max": 2.5, "gamma": 1.0, "baseOffset": 1/64, "altOffset": 1/64},
    ]
    tmap_1ch = encode_tmap_iso21496(0.0, 3.0, ch1, True, True)
    tmap_3ch = encode_tmap_iso21496(0.0, 3.0, ch3, True, True)
    bare_1ch = encode_tmap_iso21496(0.0, 3.0, ch1, True, False)
    bare_3ch = encode_tmap_iso21496(0.0, 3.0, ch3, True, False)
    assert len(tmap_1ch) == 62 and len(tmap_3ch) == 142
    assert len(bare_1ch) == 61 and len(bare_3ch) == 141

    # 8. OpcodeList2 GainMap bilinear interpolation (2x2 corner->center test)
    # Grid H=2, V=2, gains = [[1.0, 1.4], [1.2, 1.8]]
    gmap = [[1.0, 1.4], [1.2, 1.8]]
    def gm_eval(u, v, s=1.0):
        g00, g10 = gmap[0][0], gmap[0][1]
        g01, g11 = gmap[1][0], gmap[1][1]
        top = g00 * (1.0 - u) + g10 * u
        bot = g01 * (1.0 - u) + g11 * u
        g = top * (1.0 - v) + bot * v
        return g ** s
    gainmap_cases = [
        {"u": 0.25, "v": 0.50, "s_1_00": r6(gm_eval(0.25, 0.50, 1.00)), "s_0_65_pow": r6(gm_eval(0.25, 0.50, 0.65))},
        {"u": 0.75, "v": 0.25, "s_1_00": r6(gm_eval(0.75, 0.25, 1.00)), "s_0_65_pow": r6(gm_eval(0.75, 0.25, 0.65))},
    ]

    return {
        "clip_ceilings": {
            "wide_1x_postBL": round(clip_wide, 5),
            "wide_1x_c_safe": round(csafe_wide, 5),
            "uw_05x_postBL": round(clip_uw, 5),
            "uw_05x_c_safe": round(csafe_uw, 5),
            "hermite_taper_wide_1x": hermite_samples,
        },
        "granados_blue_merge": [merge_zone(0.005, 0.8335), merge_zone(0.25, 0.8335), merge_zone(3.0, 0.8335)],
        "wiener_shrinkage_cd4": wiener_cases,
        "oklab_and_agx": {
            "M1_inv_2_2": M1_inv[2][2],
            "M1_M1inv_max_identity_err": max_id_err,
            "oklab_d65_white": [r6(v) for v in p3_to_oklab([1.0, 1.0, 1.0])],
            "oklab_vivid_red_p3": [r6(v) for v in p3_to_oklab([1.0, 0.1, 0.05])],
            "agx_natural_midgray_018": [r6(v) for v in agx_p3([0.18, 0.18, 0.18])],
            "agx_natural_sunset_hdr": [r6(v) for v in agx_p3([4.0, 1.2, 0.2])],
        },
        "local_laplacian_natural": llf_samples,
        "iso21496_tmap": {
            "tmap_1ch_len": len(tmap_1ch), "tmap_1ch_hex": tmap_1ch.hex(),
            "bare_1ch_len": len(bare_1ch), "bare_1ch_hex": bare_1ch.hex(),
            "tmap_3ch_len": len(tmap_3ch), "tmap_3ch_hex": tmap_3ch.hex(),
            "bare_3ch_len": len(bare_3ch), "bare_3ch_hex": bare_3ch.hex(),
        },
        "opcodelist2_gainmap_bilinear": gainmap_cases,
    }

# ---------------------------------------------------------------------------
# Phase 4 Vectors
# ---------------------------------------------------------------------------
def build_phase4():
    # 1. Wronski structure tensor eigenvalues, eigenvectors, anisotropy & inverse covariance (48MP Low ISO)
    Jxx, Jyy, Jxy = 0.0025, 0.0004, 0.0006
    delta = math.sqrt((Jxx - Jyy)**2 + 4*Jxy*Jxy)
    l1 = 0.5*(Jxx + Jyy + delta)
    l2 = max(0.0, 0.5*(Jxx + Jyy - delta))
    e1x, e1y = (l1 - Jyy, Jxy)
    elen = math.hypot(e1x, e1y)
    e1x, e1y = e1x/elen, e1y/elen
    e2x, e2y = -e1y, e1x
    s1_l, s2_l = math.sqrt(l1), math.sqrt(l2)
    alpha_aniso = (s1_l - s2_l) / (s1_l + s2_l + 1e-12)
    A = 1.0 + alpha_aniso
    # 48MP Low ISO constants
    k_detail, k_denoise, k_stretch, k_shrink = 0.25, 3.0, 4.0, 2.0
    D_th, D_tr = 0.001, 0.006
    D = max(0.0, min(1.0, 1.0 - (s1_l - D_th) / D_tr))
    sig1_hat = k_detail / (1.0 + (k_shrink - 1.0)*alpha_aniso)
    sig2_hat = k_detail * (1.0 + (k_stretch - 1.0)*alpha_aniso)
    sig1 = (1.0 - D)*sig1_hat + D*k_detail*k_denoise
    sig2 = (1.0 - D)*sig2_hat + D*k_detail*k_denoise
    k1, k2 = sig1*sig1, sig2*sig2
    a = e1x*e1x/k1 + e2x*e2x/k2
    b = e1x*e1y/k1 + e2x*e2y/k2
    c = e1y*e1y/k1 + e2y*e2y/k2
    # Evaluate kernel weight at dx, dy offsets
    sample_weights = []
    for dx, dy in [(0.0, 0.0), (0.25, 0.0), (0.0, 0.5), (0.5, 0.5), (1.0, -0.5)]:
        q = a*dx*dx + 2.0*b*dx*dy + c*dy*dy
        sample_weights.append({"dx": dx, "dy": dy, "q": r6(q), "w": r6(math.exp(-0.5*q))})

    # 2. Tile & apron coordinate partitioning (Pass A a_A=40, Pass B a_B=80)
    def tile_grid(W, H, T, apron):
        cols = math.ceil(W / T)
        rows = math.ceil(H / T)
        last_w = W - (cols - 1)*T
        last_h = H - (rows - 1)*T
        # Sample first, interior (if any), and last tile
        def desc(tx, ty):
            cx0, cy0 = tx*T, ty*T
            cx1, cy1 = min(cx0 + T, W), min(cy0 + T, H)
            rx0, ry0 = max(0, cx0 - apron), max(0, cy0 - apron)
            rx1, ry1 = min(W, cx1 + apron), min(H, cy1 + apron)
            return {"tx": tx, "ty": ty, "core": [cx0, cy0, cx1, cy1], "roi": [rx0, ry0, rx1, ry1],
                    "roi_wh": [rx1 - rx0, ry1 - ry0]}
        return {
            "W": W, "H": H, "T": T, "apron": apron,
            "cols": cols, "rows": rows, "total_tiles": cols*rows,
            "last_core_wh": [last_w, last_h],
            "overhead_ratio_interior": r6(((T + 2*apron)/T)**2),
            "sample_tiles": [desc(0, 0), desc(min(1, cols-1), min(1, rows-1)), desc(cols-1, rows-1)],
        }

    return {
        "wronski_structure_tensor_48mp_low": {
            "J": [Jxx, Jyy, Jxy],
            "lambda1": r6(l1), "lambda2": r6(l2),
            "e1": [r6(e1x), r6(e1y)], "e2": [r6(e2x), r6(e2y)],
            "A": r6(A), "alpha_aniso": r6(alpha_aniso), "D": r6(D),
            "sigma1": r6(sig1), "sigma2": r6(sig2),
            "omega_inv_abc": [r6(a), r6(b), r6(c)],
            "kernel_weights": sample_weights,
        },
        "tile_partitioning": {
            "100MP_T1024_PassA": tile_grid(11520, 8640, 1024, 40),
            "100MP_T1024_PassB": tile_grid(11520, 8640, 1024, 80),
            "100MP_T512_PassB":  tile_grid(11520, 8640, 512,  80),
            "200MP_4x_T1024_PassA": tile_grid(16128, 12096, 1024, 40),
            "200MP_4x_T1024_PassB": tile_grid(16128, 12096, 1024, 80),
            "200MP_4x_T512_PassB":  tile_grid(16128, 12096, 512,  80),
        },
    }

vectors = {
    "schema": "lumenraw-test-vectors-v1",
    "target": "iPhone15,5 / A16 Apple8 / iOS 27.3",
    "tolerance": {"float32_rel": 1e-4, "float32_abs": 1e-5, "binary": "exact"},
    "phase2": build_phase2(),
    "phase3": build_phase3(),
    "phase4": build_phase4(),
}
OUT.write_text(json.dumps(vectors, indent=2) + "\n", encoding="utf-8")
print(f"Wrote {OUT} ({OUT.stat().st_size:,} bytes)")
print("  Oklab M1*M1_inv max err:", vectors["phase3"]["oklab_and_agx"]["M1_M1inv_max_identity_err"])
print("  Track 6 L=3.0 BLUE/Unwt SNR:", vectors["phase3"]["granados_blue_merge"][2]["snr_blue"], "/", vectors["phase3"]["granados_blue_merge"][2]["snr_unweighted"], "gain dB:", vectors["phase3"]["granados_blue_merge"][2]["blue_gain_vs_unwt_dB"])
print("  Bulb naive vs Neumaier err:", vectors["phase2"]["bulb_neumaier_vs_naive_fp32"]["naive_abs_err"], "vs", vectors["phase2"]["bulb_neumaier_vs_naive_fp32"]["neumaier_abs_err"])
print("  tmap 1ch/3ch bytes:", vectors["phase3"]["iso21496_tmap"]["tmap_1ch_len"], "/", vectors["phase3"]["iso21496_tmap"]["tmap_3ch_len"])
