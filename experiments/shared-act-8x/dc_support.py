import csv,hashlib,json,math,re
from pathlib import Path
def sha(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()

def load(p):return json.loads(Path(p).read_text())

def save(p,o):Path(p).write_text(json.dumps(o,indent=2)+'\n')

def require(condition,message):
 if not condition:raise ValueError(message)

def finite(value,positive=False):
 number=float(value);require(math.isfinite(number) and (not positive or number>0),'Invalid numeric metric: '+str(value));return number

def diagnostic(paths):
 errors=[];warnings=[]
 for p in paths:
  if not p.is_file():continue
  for line in p.read_text(errors='replace').splitlines():
   if re.search(r'^\s*Error:|\*[EF],|^\s*FATAL\b|Diagnostics summary:.*\b[1-9][0-9]* errors?\b',line,re.I):errors.append(p.name+': '+line.strip())
   elif re.search(r'^\s*Warning:|\*W,',line):warnings.append(p.name+': '+line.strip())
 return errors,warnings

def verify_evidence(bound):
 for p,digest in bound.items():require(sha(p)==digest,'Prior accepted evidence changed: '+p)

def check_dc(report,top):
 errors,warnings=diagnostic([report/'dc_stdout.log']+sorted(report.glob('dc_*.rpt')))
 require(not errors,'DC diagnostics: '+str(errors[:3]))
 data=load(report/'dc_metrics.json');require(data.get('top')==top and data.get('sram64_count')==24 and data.get('compile_clock_ns')==0.9,'DC metrics binding differs')
 require('SIXWAY E2E DC MAPPED: GENERATED top='+top in (report/'dc_stdout.log').read_text(errors='replace'),'Missing DC completion marker')
 net=report/(top+'_mapped.v');require(net.is_file() and net.stat().st_size>1000,'Missing/empty mapped netlist')
 match=re.search(r'Total cell area:\s*([0-9.eE+-]+)',(report/'dc_area.rpt').read_text(errors='replace'));require(match is not None,'Cannot parse DC cell area')
 area=finite(match[1],True)
 for n in ('dc_area_hier.rpt','dc_reference_hier.rpt','dc_qor.rpt',top+'_mapped.sdc'):require((report/n).is_file(),'Missing DC artifact: '+n)
 return area,sha(net),warnings

def check_area(report,total,expected_bits):
 data=load(report/'scope_area.json');whole=finite(data['whole_design_cell_area'],True)
 require(math.isclose(whole,total,rel_tol=1e-6,abs_tol=0.05),'PT library leaf area does not reconcile with DC whole design')
 require(data['primary_input_bits']==expected_bits,'Primary input count differs')
 sums={'sa_only':0.0,'backend':0.0};counts={'sa_only':0,'backend':0};seen=set()
 with (report/'leaf_area.tsv').open() as f:
  for row in csv.DictReader(f,delimiter='\t'):
   name=row['cell'];require(name not in seen,'Duplicate leaf cell: '+name);seen.add(name)
   area=finite(row['area']);require(area>=0,'Negative leaf area')
   require(row['backend']=='1' and row['sa_only'] in ('0','1'),'Invalid scope membership')
   sums['backend']+=area;counts['backend']+=1
   if row['sa_only']=='1':sums['sa_only']+=area;counts['sa_only']+=1
 for scope,key,count_key in [('sa_only','sa_only_cell_area','sa_leaf_cells'),('backend','backend_cell_area','backend_leaf_cells')]:
  require(counts[scope]==data[count_key] and counts[scope]>0,'Leaf count does not reconcile: '+scope)
  require(math.isclose(sums[scope],finite(data[key],True),rel_tol=1e-9,abs_tol=1e-5),'Scope leaf area does not reconcile: '+scope)
 require(sums['backend']>sums['sa_only'] and sums['backend']<=whole+0.05,'Invalid nested scope areas')
 return {scope:{'cell_area':value,'area_per_physical_pe':value/2048,'leaf_cells':counts[scope]} for scope,value in sums.items()}
