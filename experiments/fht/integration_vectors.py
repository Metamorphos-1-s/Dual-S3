"""Frozen DUAL quantizer + all 256 original V3 PEs integration vectors."""
from pathlib import Path
import json,sys

def run_integration(root,out,compile_run,rng):
    from dual_rotation_model import rotate_fp16_row,rotate_weights
    from e2e_pow2_model import (float_to_fp16_bits,quantize_activation_group,
        quantize_fp16_pow2,pow2_scale_exp,rowtriple_group_accumulate)
    from fp4_formats import ActMode
    from run_checks import write_mem
    specs=[];act=[];flips_mem=[];weights=[];wscale=[];agold=[];mgold=[];sgold=[];pgold=[];rotated_gold=[];status_gold=[];frontend_special=False
    # Includes odd/even normalization, bypass, repeated frames, and max size.
    for logn,enable in [(5,1),(6,1),(7,1),(6,0),(12,1),(5,0),(5,1),(6,1)]:
        n=1<<logn;specs.extend([logn,enable])
        flips=[bool(rng.getrandbits(1)) for _ in range(n)]
        x=[[float_to_fp16_bits(rng.randrange(-256,257)/32) for _ in range(n)]for _ in range(16)]
        if len(specs)==14:
            x[0][0]=0x7c00
        if len(specs)==16:
            x[0]=[0x7bff]*n
            flips=[False]*n
        if not enable:
            x[0][0]=0x8000  # bypass keeps raw FP16 bits until original quantizer
        xr=[rotate_fp16_row(row,flips) if enable else row[:]for row in x]
        frame_special=any((b&0x7c00)==0x7c00 for row in x for b in row) if enable else False
        frame_overflow=enable and any((b&0x7c00)==0x7c00 for row in xr for b in row)
        frontend_special |= any((b&0x7c00)==0x7c00 for row in xr for b in row)
        status_gold.append(int(frame_special or frontend_special)|(int(frame_overflow)<<1))
        w=[[rng.randrange(-32,33)/32 for _ in range(16)]for _ in range(n)]
        wr=rotate_weights(w,flips) if enable else w
        wc=[[0]*16 for _ in range(n)];we=[]
        for start in range(0,n,32):
            exps=[];groups=[]
            for col in range(16):
                wb=[float_to_fp16_bits(wr[k][col])for k in range(start,start+32)]
                exp=pow2_scale_exp(max(b&0x7fff for b in wb),ActMode.E2M1);exps.append(exp)
                for k,bit in enumerate(wb,start):wc[k][col]=quantize_fp16_pow2(bit,ActMode.E2M1,exp)
            we.extend([exps]*32)
            groups=[quantize_activation_group(row[start:start+32])for row in xr]
            for k in range(32):
                agold.append(sum(g.codes[k]<<(4*r)for r,g in enumerate(groups)))
                mgold.append(sum(int(g.mode)<<r for r,g in enumerate(groups)))
                sgold.append(sum((g.scale_exp&255)<<(8*r)for r,g in enumerate(groups)))
            sums=[]
            for r,g in enumerate(groups):
                for col in range(16):
                    sums.append(rowtriple_group_accumulate(g.codes,g.mode,[wc[k][col]for k in range(start,start+32)]))
            pgold.append(sum((v&65535)<<(16*p)for p,v in enumerate(sums)))
        for k in range(n):
            act.append(sum(x[r][k]<<(16*r)for r in range(16)))
            rotated_gold.append(sum(xr[r][k]<<(16*r)for r in range(16)))
            flips_mem.append(int(flips[k]))
            weights.append(sum(wc[k][col]<<(4*col)for col in range(16)))
            wscale.append(sum((we[k][col]&255)<<(8*col)for col in range(16)))
    write_mem(out/'integration_spec.mem',[len(specs)//2]+specs,32)
    for name,v,width in [('tile_input',act,256),('tile_flip',flips_mem,1),('tile_weight',weights,64),
                         ('tile_wscale',wscale,128),('rotated_gold',rotated_gold,256),('status_gold',status_gold,2),('quant_gold',agold,64),('mode_gold',mgold,16),
                         ('scale_gold',sgold,128),('pe_gold',pgold,4096)]:write_mem(out/(name+'.mem'),v,width)
    sources=sorted((root/'rtl').glob('*.sv'))+sorted((root/'reference/rtl').glob('*.sv'))+sorted((root/'reference/pe').glob('*.sv'))+[root/'tb/tb_dual_rotating_frontend.sv']
    log=compile_run('tb_dual_rotating_frontend',sources,out)
    assert 'DUAL_ROTATING_FRONTEND_PASS' in log
    return {'status':'PASS','frames':len(specs)//2,'k_beats':len(act),'pe_group_results':len(pgold)*256,
            'sizes':[32,64,128,4096],'checks':['signed full FHT','paired offline weight generation',
            'frozen K32 quantizer codes/modes/scales','atomic weight join','group flags','all 256 original V3 PE group sums',
            'source/output stalls','bypass','frame drain/restart','special input and FP16 overflow status'],
            'limit':'Test harness connects original PEs without systolic skew. Full server array top and CAcc not tested here.'}
