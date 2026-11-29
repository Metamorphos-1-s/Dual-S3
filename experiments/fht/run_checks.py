#!/usr/bin/env python3
"""Reproducible DUAL-only checks; Python stdlib + Icarus Verilog >=11.
Run from any directory: python3 /path/to/run_checks.py
Optional IVERILOG, VVP and IVERILOG_IVL environment variables select tools.
"""
from pathlib import Path
import hashlib,json,math,os,random,shutil,struct,subprocess,sys,time
ROOT=Path(__file__).resolve().parent
sys.path.insert(0,str(ROOT/'model'))
sys.path.insert(0,str(ROOT/'reference/model'))
from dual_rotation_model import *

def write_mem(path,values,width):
    mask=(1<<width)-1
    path.write_text(''.join(f'{v&mask:0{(width+3)//4}x}\n' for v in values))

def execute(argv,directory,log,timeout=120):
    with (directory/log).open('w') as logfile:
        p=subprocess.run(argv,cwd=directory,text=True,stdout=logfile,
                         stderr=subprocess.STDOUT,timeout=timeout)
    output=(directory/log).read_text()
    if p.returncode:
        raise RuntimeError(f'{argv[0]} failed: {output[-6000:]}')
    return output

def compile_run(top,sources,directory,args=(),defines=()):
    iv=os.environ.get('IVERILOG') or shutil.which('iverilog')
    vv=os.environ.get('VVP') or shutil.which('vvp')
    if not iv or not vv:
        raise RuntimeError('Icarus Verilog required: load edago, or install/select iverilog and vvp')
    cmd=[iv]
    if os.environ.get('IVERILOG_IVL'):cmd+=['-B',os.environ['IVERILOG_IVL']]
    cmd+=['-g2012','-s',top,'-o',str(directory/(top+'.vvp'))]
    cmd += ['-D'+d for d in defines]
    cmd += [str(p) for p in sources]
    execute(cmd,directory,top+'_compile.log')
    return execute([vv,str(directory/(top+'.vvp')),*args],directory,top+'.log',300)

def main():
    import argparse
    parser=argparse.ArgumentParser()
    parser.add_argument('--output',type=Path,default=ROOT/'results')
    parser.add_argument('--stage',choices=['all','core','integration'],default='all')
    a=parser.parse_args();out=a.output.resolve();out.mkdir(parents=True,exist_ok=True)
    started=time.time();report={'status':'RUNNING','scope':'DUAL only','not_run':['DC','PrimeTime','foundry SRAM characterization','physical implementation','full server E2E','model accuracy evaluation']}
    (out/'summary.json').write_text(json.dumps(report,indent=2)+'\n')
    rng=random.Random(20261103)
    # Frozen original files are never edited, including compatibility simulation.
    manifest=json.loads((ROOT/'reference/SHA256.json').read_text())
    for rel,h in manifest.items():
        assert hashlib.sha256((ROOT/rel).read_bytes()).hexdigest()==h,rel
    report['frozen_reference_hashes']='PASS'
    for k in range(13):check_schedule(1<<k)
    report['bank_schedule']='PASS N=1..4096, all powers of two; all batches checked'
    errors=[]
    for n in [8,32,64,128,1024]:
        x=[rng.uniform(-4,4) for _ in range(n)]
        w=[[rng.uniform(-2,2) for _ in range(3)]for _ in range(n)]
        errors.append(verify_linear_identity(x,w,[bool(rng.randrange(2))for _ in range(n)]))
    assert max(errors)<1e-9
    report['paired_weight_identity']={'status':'PASS','max_abs_error':max(errors),'note':'unquantized float reference, not trained-model accuracy'}
    rtl=sorted((ROOT/'rtl').glob('*.sv'))
    if a.stage in ('all','core'):
        inputs=[];gold=[];spec=[]
        maxfp=2047<<29
        for k in range(13):
            n=1<<k
            vectors=[[0]*n,[maxfp]+[0]*(n-1),[maxfp if i%2 else -maxfp for i in range(n)],
                     [rng.randrange(-maxfp,maxfp+1) for _ in range(n)]]
            for v in vectors:
                spec.extend([k,0]);inputs.extend(v);gold.extend(fht(v))
            v=[rng.randrange(-maxfp,maxfp+1) for _ in range(n)]
            spec.extend([k,1]);inputs.extend(v);gold.extend(v)
        write_mem(out/'engine_input.mem',inputs,41);write_mem(out/'engine_gold.mem',gold,53)
        write_mem(out/'engine_spec.mem',[len(spec)//2]+spec,32)
        log=compile_run('tb_dual_fht_engine',rtl+[ROOT/'tb/tb_dual_fht_engine.sv'],out)
        assert 'DUAL_FHT_ENGINE_PASS' in log
        report['engine']={'status':'PASS','frames':len(spec)//2,'elements':len(gold),'checks':['exact sums','bypass','natural order','tail keep','input bubbles','output backpressure','latched config','invalid config','clear/recovery']}
        encv=[];encl=[]
        for k in range(13):
            v=[0,1,-1,(1<<52)-1,-((1<<52)-1),1023,1024,1025,-1025,maxfp,-maxfp]
            v += [rng.randrange(-(1<<52)+1,1<<52) for _ in range(500)]
            for e in range(-24,16):
                # Directed representable values and nearby RTNE boundaries.
                for m in [1,3,1023,1025,2047,2049]:
                    z=round(math.ldexp(m,e+24+k//2-10))
                    if z<(1<<52):v.extend([z,-z,z+1,-z-1])
            encv.extend(v);encl.extend([k]*len(v))
        encg=[normalized_fp16(v,k) for v,k in zip(encv,encl)]
        write_mem(out/'codec_input.mem',encv,53);write_mem(out/'codec_log.mem',encl,5)
        write_mem(out/'codec_gold.mem',encg,16)
        write_mem(out/'decode_gold.mem',[fp16_to_q24(b)[0]for b in range(65536)],41)
        log=compile_run('tb_dual_codec',rtl+[ROOT/'tb/tb_dual_codec.sv'],out,[f'+N={len(encv)}'])
        assert 'DUAL_CODEC_PASS' in log
        report['codec']={'status':'PASS','fp16_decode_patterns':65536,'encode_vectors':len(encv),'odd_log2_normalization':'Q48 reciprocal sqrt(2); golden uses same documented coefficient'}
        macro_dir=out/'macro_adapter';macro_dir.mkdir(exist_ok=True)
        log=compile_run('tb_dual_fht_bank',rtl+[ROOT/'tb/dual_fht_macro_models.sv',ROOT/'tb/tb_dual_fht_bank.sv'],
                        macro_dir,defines=['DUAL_FHT_TSMC_HSSRAM'])
        assert 'DUAL_FHT_BANK_PASS' in log
        report['macro_adapter']={'status':'PASS','widths':[16,53],'depth':512,'reads_per_width':2048,
                                 'limit':'functional stubs only; no foundry timing/power verification'}
    if a.stage in ('all','integration'):
        from integration_vectors import run_integration
        report['integration']=run_integration(ROOT,out,compile_run,rng)
    report['status']='PASS';report['elapsed_seconds']=round(time.time()-started,3)
    report['source_sha256']={str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest()
                            for folder in ('rtl','model','tb') for p in sorted((ROOT/folder).glob('*')) if p.is_file()}
    (out/'summary.json').write_text(json.dumps(report,indent=2,ensure_ascii=False)+'\n')
    print(json.dumps(report,indent=2,ensure_ascii=False))

if __name__=='__main__':
    try:main()
    except Exception as e:
        failure_dir=ROOT/'results'
        if '--output' in sys.argv:failure_dir=Path(sys.argv[sys.argv.index('--output')+1]).resolve()
        failure_dir.mkdir(parents=True,exist_ok=True)
        (failure_dir/'summary.json').write_text(json.dumps({'status':'FAIL','error':str(e)},indent=2)+'\n')
        print('DUAL_ROTATION_CHECK_FAILED:',e,file=sys.stderr);sys.exit(1)
