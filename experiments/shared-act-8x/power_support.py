import collections,csv,hashlib,json,math,re,threading,time
from decimal import Decimal
from pathlib import Path
RTL=['rtl/pkg/fp4_types_pkg.sv', 'rtl/preprocess/fp16_abs_to_fixed.sv', 'rtl/preprocess/fp16_pow2_fp4_quantizer.sv', 'rtl/codec/fp4_act_basis_decode.sv', 'rtl/codec/fp4_e2m1_weight_decode.sv', 'rtl/codec/fp4_e2m1_weight_row_triple_decode.sv', 'rtl/datapath/shift_candidate_gen.sv', 'rtl/datapath/shift_term_select.sv', 'rtl/datapath/single_shift_pair_select.sv', 'rtl/datapath/row_triple_gen.sv', 'rtl/datapath/rowfactor_product_select.sv', 'rtl/datapath/signed_shift_accum.sv', 'rtl/datapath/signed_magnitude_accum.sv', 'rtl/datapath/fused_signed_shift_accum.sv', 'rtl/control/group_counter.sv', 'rtl/control/stream_delay.sv', 'rtl/pe/mixshift_pe_core.sv', 'rtl/pe/mixshift_fused_pe_core.sv', 'rtl/pe/mixshift_single_select_pe_core.sv', 'rtl/pe/mixshift_row_triple_pe_core.sv', 'rtl/array/mixshift_array_boundary_pipeline.sv', 'rtl/top/mixshift_array16x16_flat_c16_row_triple_top.sv', 'rtl/postprocess/signed_int_pow2_to_fp16.sv', 'rtl/postprocess/signed_pow2_align_sat.sv', 'rtl/postprocess/pow2_cacc_dequant_stream.sv', 'rtl/memory/fp16_group_hssram.sv', 'rtl/preprocess/fp16_dual_codebook_frontend_sram.sv', 'rtl/sixway_dual3/dual_s3_shared_narrow_tile.sv', 'rtl/sixway_dual3/dual_s3_shared_act_8x_branch.sv', 'rtl/sixway_dual3/dual_s3_shared_act_8x_top.sv']
SIM_TOP='tb_sixway_power'
ACTIVITY_ROOT='tb_sixway_activity/dut'
BASE_PRIMARY={'clk': 1, 'rst_n': 1, 'clear_i': 1, 'in_valid_i': 1, 'final_kgroup_i': 1, 'act_fp16_i': 256, 'weight_code_i': 512, 'weight_scale_exp_i': 1024}
PRIMARY_WIDTHS={'clk': 1, 'rst_n': 1, 'clear_i': 1, 'in_valid_i': 1, 'final_kgroup_i': 1, 'act_fp16_i': 256, 'weight_code_i': 512, 'weight_scale_exp_i': 1024}
def sha(path):
 digest=hashlib.sha256()
 with Path(path).open('rb') as stream:
  for block in iter(lambda:stream.read(1048576),b''):digest.update(block)
 return digest.hexdigest()

def load_json(path):return json.loads(Path(path).read_text())

def write_json(path,value):Path(path).write_text(json.dumps(value,indent=2)+'\n')

def require(condition,message):
 if not condition:raise ValueError(message)

def coverage(text):
    result={}
    for label in ('Nets','Primary Input','Memory','Combinational'):
        line=next((s for s in text.splitlines() if re.match(r'^\s*'+re.escape(label)+r'\s+',s)),None)
        values=re.findall(r'(\d+)\(([0-9.]+)%\)',line or '')
        if len(values)>=10:
            result[label]={'file_count':int(values[0][0]),'file_percent':float(values[0][1]),
                'default_count':int(values[6][0]),'default_percent':float(values[6][1]),
                'propagated_count':int(values[7][0]),'not_annotated_count':int(values[9][0])}
    return result

def power_summary(text):
    scales={'W':1000,'mW':1,'uW':.001,'nW':.000001,'pW':.000000001}
    result={}
    for label in ('Dynamic','Leakage'):
        m=re.search(label+r' Power Units\s*=\s*([0-9.eE+\-]+)\s*(mW|uW|nW|pW|W)\b',text)
        if m:result[label.lower()+'_unit_mw']=float(m[1])*scales[m[2]]
    keys=[('Net Switching Power','switching_mw','dynamic'),('Cell Internal Power','internal_mw','dynamic'),
          ('Cell Leakage Power','leakage_mw','leakage')]
    for label,key,unit in keys:
        m=re.search(re.escape(label)+r'\s*=\s*([0-9.eE+\-]+)',text)
        scale=result.get(unit+'_unit_mw')
        if m and scale is not None:result[key]=float(m[1])*scale
    if result.get('dynamic_unit_mw')==result.get('leakage_unit_mw') and 'dynamic_unit_mw' in result:
        m=re.search(r'^\s*Total Power\s*=\s*([0-9.eE+\-]+)',text,re.M)
        if m:result['reported_total_mw']=float(m[1])*result['dynamic_unit_mw']
        for group in ('clock_network','memory'):
            m=re.search(r'^\s*'+group+r'\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)',text,re.M)
            if m:result[group+'_total_mw']=float(m[4])*result['dynamic_unit_mw']
    return result

def summarize_default_audit(directory,overview):
    """Classify every canonical net by actual leaf/top-port connectivity."""
    directory=Path(directory)
    metrics=json.loads((directory/'default_audit_metrics.json').read_text())
    with (directory/'default_nets.tsv').open() as f:nets=list(csv.DictReader(f,delimiter='\t'))
    with (directory/'default_connections.tsv').open() as f:connections=list(csv.DictReader(f,delimiter='\t'))
    if len({r['net'] for r in nets})!=len(nets):raise ValueError('Duplicate canonical default-net rows')
    expected_count=overview.get('Nets',{}).get('default_count')
    if expected_count is None or len(nets)!=expected_count:
        raise ValueError('Canonical default-net count differs from overview: %s versus %s'%(len(nets),expected_count))
    if metrics.get('canonical_net_count')!=len(nets) or metrics.get('connection_count')!=len(connections):
        raise ValueError('Default audit record counts disagree with metrics')
    if type(metrics.get('hierarchical_segment_count')) is not int or metrics['hierarchical_segment_count']<len(nets):
        raise ValueError('Invalid hierarchical segment count')
    known={r['net'] for r in nets};by_net=collections.defaultdict(list);cells=set();driver_refs=collections.Counter()
    for row in connections:
        if row['net'] not in known:raise ValueError('Connection references unlisted net')
        if row['object_class'] not in ('pin','port') or row['direction'] not in ('in','out','inout'):
            raise ValueError('Unknown leaf connection class/direction')
        if row['object_class']=='pin':
            if not row['cell'] or not row['reference'] or 'QUERY_ERROR' in (row['cell'],row['reference']):
                raise ValueError('Missing leaf connection cell/reference')
            cells.add(row['cell'])
        by_net[row['net']].append(row)
    if metrics.get('affected_cell_count')!=len(cells):raise ValueError('Affected-cell count differs from records')
    categories=collections.Counter();hierarchies=collections.Counter();examples=collections.defaultdict(list)
    fields=['leaf_drivers','leaf_loads','leaf_inouts','input_ports','output_ports','inout_ports']
    for row in nets:
        if row['source'].strip().casefold()!='default':raise ValueError('Audit includes non-default net')
        rate,prob=float(row['toggle_rate']),float(row['static_probability'])
        if not math.isfinite(rate) or rate<0 or not math.isfinite(prob) or not 0<=prob<=1:
            raise ValueError('Invalid default-net activity values')
        counts={name:int(row[name]) for name in fields}
        if any(n<0 for n in counts.values()):raise ValueError('Negative connectivity count')
        listed=by_net[row['net']]
        if len({r['object'] for r in listed})!=len(listed):raise ValueError('Duplicate connection object on a net')
        actual=collections.Counter()
        for r in listed:
            key=({'in':'leaf_loads','out':'leaf_drivers','inout':'leaf_inouts'} if r['object_class']=='pin'
                else {'in':'input_ports','out':'output_ports','inout':'inout_ports'})[r['direction']]
            actual[key]+=1
        if int(row['connection_count'])!=len(listed) or any(counts[k]!=actual[k] for k in fields):
            raise ValueError('Connection detail/count mismatch: '+row['net'])
        if counts['leaf_inouts'] or counts['inout_ports']:category='INOUT_CONNECTION_REVIEW_REQUIRED'
        elif counts['leaf_loads'] or counts['output_ports']:
            category='LOADED_DEFAULT_ACTIVITY_REVIEW_REQUIRED' if counts['leaf_drivers']+counts['input_ports'] else 'LOADED_WITHOUT_DRIVER_REVIEW_REQUIRED'
        elif counts['leaf_drivers']+counts['input_ports']:category='NO_FUNCTIONAL_LOADS'
        else:category='NO_LEAF_OR_TOP_PORT_CONNECTIONS'
        if counts['leaf_drivers']+counts['input_ports']>1:category='MULTIPLE_DRIVERS_REVIEW_REQUIRED'
        categories[category]+=1
        parent=row['net'].rsplit('/',1)[0] if '/' in row['net'] else '(top)'
        hierarchy='/'.join(parent.split('/')[:2])
        hierarchies[hierarchy]+=1
        driver_refs.update({r['reference'] for r in listed if r['object_class']=='pin' and r['direction'] in ('out','inout')})
        if len(examples[category])<3:
            examples[category].append({'net':row['net'],'leaf_drivers':[r['object'] for r in listed if r['object_class']=='pin' and r['direction']=='out'][:4],
                'leaf_loads':[r['object'] for r in listed if r['object_class']=='pin' and r['direction']=='in'][:4],
                'ports':[r['object'] for r in listed if r['object_class']=='port'][:4]})
    functional=sum(v for k,v in categories.items() if 'REVIEW_REQUIRED' in k)
    return {'collection_status':'COMPLETE','hierarchical_segment_count':metrics['hierarchical_segment_count'],
        'canonical_default_net_count':len(nets),'overview_default_net_count':expected_count,
        'connection_count':len(connections),'affected_cell_count':len(cells),
        'classification_counts':dict(sorted(categories.items())),
        'status':'FUNCTIONAL_DEFAULT_CONNECTIONS_REMAIN' if functional else 'NO_FUNCTIONAL_LOADS_ON_DEFAULT_NETS',
        'review_required_net_count':functional,'examples':dict(examples),
        'top_hierarchies':hierarchies.most_common(10),'driver_reference_net_counts':driver_refs.most_common(10),
        'power_activity_accepted':False}

def normalize_vcd(source,destination):
    widths={};padded=0;ended=False
    with source.open() as inp,destination.open('x') as out:
        for line in inp:
            fields=line.split();out.write(line)
            if fields[:1]==['$var']:widths[fields[3]]=max(widths.get(fields[3],0),int(fields[2]))
            if fields[:1]==['$enddefinitions']:ended=True;break
        if not ended:raise ValueError('Incomplete VCD header')
        for line in inp:
            fields=line.split()
            if fields and fields[0].startswith(('b','B')):
                if len(fields)!=2 or fields[1] not in widths:raise ValueError('Unknown VCD vector identifier')
                token,identifier=fields;digits=token[1:];width=widths[identifier]
                if not digits or not re.fullmatch('[01xXzZ]+',digits) or len(digits)>width:raise ValueError('Invalid VCD vector width/value')
                if len(digits)<width:
                    fill=digits[0] if digits[0] in 'xXzZ' else '0';padded+=1
                    line=token[0]+fill*(width-len(digits))+digits+' '+identifier+'\n'
            out.write(line)
    return {'identifiers':len(widths),'padded_vectors':padded,'source_sha256':sha(source),'normalized_sha256':sha(destination)}

def tcl_word(value):
    text = str(value)
    for old, new in (('\\', '\\\\'), ('"', '\\"'), ('$', '\\$'), ('[', '\\['), ('\n', '\\n'), ('\r', '\\r')):
        text = text.replace(old, new)
    return '"' + text + '"'

def with_progress(label,function,*args):
    done=threading.Event();started=time.monotonic()
    def pulse():
        while not done.wait(10):print(label+' running: %ds'%(time.monotonic()-started),flush=True)
    thread=threading.Thread(target=pulse,daemon=True);thread.start()
    try:return function(*args)
    finally:done.set();thread.join()

def header(path):
    scopes=[];entries={};observers={};ended=False
    with Path(path).open() as stream:
        for line in stream:
            fields=line.split()
            if not fields:continue
            if fields[0]=='$scope':scopes.append(fields[2].lstrip('\\'))
            elif fields[0]=='$upscope':scopes.pop()
            elif fields[0]=='$var':
                name=fields[4].lstrip('\\')
                # Some dumpers attach the full packed range to a reference token.
                packed=re.fullmatch(r'(.+)\[(\d+):(\d+)\]',name)
                if packed and int(packed[2])==int(fields[2])-1 and packed[3]=='0':name=packed[1]
                # Unpacked subscripts can be separate tokens; packed ranges contain ':'.
                for token in fields[5:-1]:
                    if re.fullmatch(r'(?:\[\d+\])+',token):name+=token
                key='/'.join(scopes+[name]);value=(int(fields[2]),fields[3])
                if key in entries and entries[key]!=value:raise ValueError('Ambiguous VCD declaration: '+key)
                entries[key]=value
                if scopes==[SIM_TOP] and name.startswith('power_word_'):
                    # A packed one-bit wire may be printed as name[0] or name [0].
                    # Canonicalize only our known packed wires, never RTL array indices.
                    reference=fields[4].lstrip('\\')+''.join(fields[5:-1])
                    match=re.fullmatch(r'(power_word_\d+)(.*)',reference)
                    if not match:raise ValueError('Malformed packed observer: '+reference)
                    base,suffix=match.groups();width=value[0]
                    legal=('', '[%d:0]'%(width-1))+(('[0]',) if width==1 else ())
                    if suffix not in legal:raise ValueError('Unexpected packed observer range: '+reference)
                    if base in observers and observers[base]!=value:raise ValueError('Ambiguous packed observer: '+base)
                    observers[base]=value
            elif fields[0]=='$enddefinitions':ended=True;break
    if not ended or scopes:raise ValueError('Incomplete VCD header')
    return entries,observers

def vcd_scale(path):
    lines=[]
    with Path(path).open() as stream:
        for line in stream:
            lines.append(line)
            if line.split()[:1]==['$enddefinitions']:break
        else:raise ValueError('Incomplete VCD header')
    found=re.findall(r'\$timescale\s+(1|10|100)\s*(s|ms|us|ns|ps|fs)\s+\$end',''.join(lines))
    if len(found)!=1:raise ValueError('Missing or ambiguous VCD timescale')
    multiplier,unit=found[0]
    tick_ns=Decimal(multiplier)*(Decimal(10)**{'s':9,'ms':6,'us':3,'ns':0,'ps':-3,'fs':-6}[unit])
    return multiplier+unit,tick_ns

def primary_aliases(entries,prefix):
    aliases={};proof={}
    for name,width in PRIMARY_WIDTHS.items():
        direct=prefix+name;inner=prefix+''+name
        candidates=[path for path in (direct,inner) if entries.get(path,(None,None))[0]==width]
        if candidates:
            original=candidates[0];aliases[direct]=entries[original]
            signal={'source_path':original,'target_name':name,'width':width,'identifier':entries[original][1]}
            proof[name]=dict(signal,encoding='vector',signals=[signal])
            continue
        # Incisive may dump a packed bus as independently identified scalar bits.
        # Preserve each bit's actual identifier and index instead of synthesizing a bus.
        found=False
        for base in (direct,inner):
            pattern=re.compile(re.escape(base)+r'\[([0-9]+)\]$')
            bits={}
            for path,value in entries.items():
                match=pattern.fullmatch(path)
                if not match:continue
                bit=int(match[1])
                if bit in bits:raise ValueError('Ambiguous scalar input bit: '+base+'[%d]'%bit)
                bits[bit]=(path,value)
            if set(bits)!=set(range(width)) or any(value[0]!=1 for path,value in bits.values()):continue
            signals=[]
            for bit in range(width):
                original,value=bits[bit];target=name+'[%d]'%bit;aliases[prefix+target]=value
                signals.append({'source_path':original,'target_name':target,'bit':bit,'width':1,'identifier':value[1]})
            proof[name]={'width':width,'encoding':'scalar_bits','signals':signals};found=True;break
        if not found:
            examples=[(k,v[0]) for k,v in entries.items() if k.startswith(prefix) and name in k.rsplit('/',1)[-1]][:6]
            raise ValueError('Missing/wrong-width primary input %s expected=%d candidates=%s'%(direct,width,examples))
    return aliases,proof

def isolate_variant_vcd(source,destination,variant,measured):
    """Emit one coherent module tree; copy selected original events without edits."""
    entries,_=header(source);prefix=SIM_TOP+'/dut/'
    aliases,primary=primary_aliases(entries,prefix)
    selected={ACTIVITY_ROOT+'/'+k[len(prefix):]:v for k,v in entries.items() if k.startswith(prefix)}
    selected.update({ACTIVITY_ROOT+'/'+k[len(prefix):]:v for k,v in aliases.items()})
    if not selected:raise ValueError('Empty variant VCD subtree')
    widths={};tree={}
    primary_bits={ACTIVITY_ROOT+'/'+signal['target_name']:(name,signal['bit'])
                  for name,port in primary.items() if port['encoding']=='scalar_bits' for signal in port['signals']}
    def vcd_identifier(name):return name if re.fullmatch(r'[A-Za-z_$][A-Za-z0-9_$]*',name) else '\\'+name
    for path,(width,identifier) in sorted(selected.items()):
        if identifier in widths and widths[identifier]!=width:raise ValueError('Aliased VCD identifier has incompatible widths')
        widths[identifier]=width;pieces=path.split('/');node=tree
        for piece in pieces[:-1]:node=node.setdefault(piece,{})
        if path in primary_bits:
            name,bit=primary_bits[path];reference=name+' [%d]'%bit;packed_range=''
        else:reference=vcd_identifier(pieces[-1]);packed_range='' if width==1 else ' [%d:0]'%(width-1)
        node.setdefault('__vars__',[]).append('$var wire %d %s %s%s $end\n'%(width,identifier,reference,packed_range))
    def emit(node):
        text=''.join(node.get('__vars__',[]))
        for name,child in node.items():
            if name=='__vars__':continue
            text+='$scope module '+vcd_identifier(name)+' $end\n'+emit(child)+'$upscope $end\n'
        return text
    scale,tick_ns=vcd_scale(source)
    start=Decimal(str(measured['start_ns']))/tick_ns;stop=Decimal(str(measured['stop_ns']))/tick_ns
    if start!=start.to_integral_value() or stop!=stop.to_integral_value():raise ValueError('Measurement window does not align to VCD ticks')
    start,stop=int(start),int(stop)
    if stop<=start:raise ValueError('Invalid measurement window')
    primary_ids={signal['identifier'] for port in primary.values() for signal in port['signals']}
    counts=collections.Counter();known=collections.Counter()
    clock_id=primary['clk']['signals'][0]['identifier'];last_clock=None;edges=[];edge_count=0;previous_edge=None
    min_step=None;max_step=None;first=None;last=None;current=None;events=0;body_hash=hashlib.sha256()
    initial_zero=False;primary_state={};start_known=None
    with Path(source).open() as inp,Path(destination).open('x') as out:
        for line in inp:
            if line.split()[:1]==['$enddefinitions']:break
        out.write('$timescale '+scale+' $end\n'+emit(tree)+'$enddefinitions $end\n')
        comment=False
        for line in inp:
            text=line.strip();fields=text.split()
            if not fields:continue
            if comment:
                if '$end' in fields:comment=False
                continue
            if fields[0]=='$comment':
                comment='$end' not in fields[1:];continue
            # Before the first timestamp, VCD initial values are at time zero.
            # Make this explicit before $dumpvars, never inside its value block.
            if current is None and not text.startswith('#'):
                current=first=last=0;initial_zero=True
                out.write('#0\n');body_hash.update(b'#0\n')
            if text.startswith('#'):
                if not re.fullmatch(r'#[0-9]+',text):raise ValueError('Invalid VCD timestamp')
                stamp=int(text[1:])
                if current is not None and stamp<current:raise ValueError('Nonmonotonic VCD timestamps')
                if stamp>start and start_known is None:
                    start_known={identifier for identifier,value in primary_state.items() if not re.search('[xXzZ]',value)}
                    if primary_ids-start_known:raise ValueError('Primary inputs are not known at the beginning of the measurement window')
                    # A clock value established before the window remains in force.
                    if last_clock is None:last_clock=primary_state[clock_id]
                current=stamp;first=stamp if first is None else first;last=stamp
                out.write(line);body_hash.update(line.encode());continue
            if text.startswith('$'):
                if text not in ('$dumpvars','$dumpall','$dumpon','$dumpoff','$end'):raise ValueError('Unsupported VCD event directive: '+text[:100])
                out.write(line);body_hash.update(line.encode());continue
            if text[0] in '01xXzZ':identifier=text[1:];digits=text[0]
            elif text[0] in 'bB' and len(fields)==2:identifier=fields[1];digits=fields[0][1:]
            elif text[0] in 'rR' and len(fields)==2:
                if fields[1] in widths:raise ValueError('Real-valued event in hardware activity subtree')
                continue
            else:raise ValueError('Unsupported VCD event: '+text[:100])
            if identifier not in widths:continue
            if len(digits)!=widths[identifier] or not re.fullmatch('[01xXzZ]+',digits):raise ValueError('Unnormalized variant VCD event')
            out.write(line);body_hash.update(line.encode());events+=1
            if identifier in primary_ids and current<=start:primary_state[identifier]=digits
            if start<=current<=stop:
                if identifier in primary_ids:
                    counts[identifier]+=1
                    if not re.search('[xXzZ]',digits):known[identifier]+=1
                if identifier==clock_id:
                    if digits in ('0','1'):
                        if last_clock is not None and digits!=last_clock:
                            edge_count+=1
                            if len(edges)<4:edges.append(current)
                            if previous_edge is not None:
                                step=current-previous_edge
                                min_step=step if min_step is None else min(min_step,step)
                                max_step=step if max_step is None else max(max_step,step)
                            previous_edge=current
                        last_clock=digits
                    else:last_clock=None
    if first is None or first>start or last<stop:raise ValueError('VCD timestamp span does not cover the complete measurement window')
    if start_known is None or primary_ids-start_known:raise ValueError('Primary inputs lack a known state at the measurement start')
    if primary_ids-(set(known)|start_known):raise ValueError('Primary inputs lack known measured VCD events')
    duration=Decimal(str(measured['stop_ns']))-Decimal(str(measured['start_ns']))
    expected_edges=duration*2/Decimal(str(measured.get('nominal_clock_ns',1.0)))
    half_period=Decimal(str(measured.get('nominal_clock_ns',1.0)))/2
    if abs(Decimal(edge_count)-expected_edges)>4 or min_step is None or min_step*tick_ns!=half_period or max_step*tick_ns!=half_period:
        raise ValueError('Measured clock events do not match the complete nominal-clock window')
    after,_=header(destination)
    if after!=selected:raise ValueError('Variant VCD declarations changed unexpectedly')
    return {'variant':variant,'source_prefix':prefix[:-1],'strip_path':ACTIVITY_ROOT,'timescale':scale,
        'tick_ns':str(tick_ns),'window_ns':[measured['start_ns'],measured['stop_ns']],
        'window_vcd_ticks':[start,stop],'first_vcd_tick':first,'last_vcd_tick':last,
        'implicit_time_zero_made_explicit':initial_zero,'primary_known_at_window_start':True,
        'carried_primary_identifiers_without_in_window_events':len(start_known-set(counts)),
        'primary_input_bits':sum(PRIMARY_WIDTHS.values()),'primary_inputs':primary,
        'primary_known_event_counts':{name:{'bits':port['width'],'identifiers':len({s['identifier'] for s in port['signals']}),
            'minimum_known_events':min(known[s['identifier']] for s in port['signals'])} for name,port in primary.items()},
        'clock_edges':edge_count,'clock_first_edges_vcd_ticks':edges,'declarations':len(selected),'identifiers':len(widths),
        'selected_value_events':events,'selected_event_body_sha256':body_hash.hexdigest(),
        'isolated_sha256':sha(destination),'method':'Single module tree; verified transparent-wrapper port aliases; original value records and explicit timestamps unchanged; implicit initial time zero made explicit when needed',
        'physical_implementation_run':False}

def prepare_words(source,destination,records):
    entries,observers=header(source);tree={};missing=0
    for record in records:
        observed=observers.get(record['observer'])
        if observed is None or observed[0]!=record['width']:
            examples=[k for k in entries if record['observer'] in k.rsplit('/',1)[-1]][:4]
            raise ValueError('Missing or wrong-width packed observer: %s expected=%d observed=%s declarations=%s'%
                (record['observer'],record['width'],observed,examples))
        path=record['path'];native=entries.get(path)
        if native is not None:
            if native[0]!=record['width']:raise ValueError('Wrong native array width')
            continue
        node=tree
        pieces=path.split('/')
        for piece in pieces[:-1]:node=node.setdefault(piece,{})
        node.setdefault('__vars__',[]).append('$var wire %d %s \\%s [%d:0] $end\n'%(record['width'],observed[1],pieces[-1],record['width']-1))
        missing+=1
    def emit(node):
        result=list(node.get('__vars__',[]))
        for name,child in node.items():
            if name=='__vars__':continue
            result+=['$scope module '+name+' $end\n']+emit(child)+['$upscope $end\n']
        return result
    body_hash=hashlib.sha256()
    with Path(source).open('rb') as inp,Path(destination).open('xb') as out:
        while True:
            line=inp.readline()
            if not line:raise ValueError('Incomplete VCD')
            if line.split()[:1]==[b'$enddefinitions']:
                out.write(''.join(emit(tree)).encode());out.write(line);break
            out.write(line)
        for chunk in iter(lambda:inp.read(1048576),b''):body_hash.update(chunk);out.write(chunk)
    after,_=header(destination)
    if any(after.get(r['path'],(None,None))[0]!=r['width'] for r in records):raise ValueError('Incomplete prepared array declarations')
    return {'observer_words':len(records),'observer_bits':sum(r['width'] for r in records),'added_declarations':missing,
        'event_body_sha256':body_hash.hexdigest(),'method':'Testbench packed wires mirror actual RTL words; reuse event identifiers; event body unchanged'}

def sram_overlay(source,destination,variant):
    entries,_=header(source);prefix=SIM_TOP+'/dut/'
    buses=[]
    for bank in range(2):
        for word in range(12):
            rtl='u_frontend/gen_replay_sram[%d]/u_group_sram/gen_payload_768/gen_words[%d]/u_word/rdata_o'%(bank,word)
            width,identifier=entries.get(prefix+rtl,(0,None))
            if width!=64:raise ValueError('Missing actual SRAM output: '+prefix+rtl)
            cell='u_frontend/gen_replay_sram_%d__u_group_sram/gen_payload_768_gen_words_%d__u_word/gen_64_u_sram'%(bank,word)
            buses.append({'bank':bank,'word':word,'rtl':rtl,'cell':cell,'identifier':identifier})
    ids={b['identifier'] for b in buses}
    if len(ids)!=24:raise ValueError('SRAM waveform identifiers are not independent')
    tree={}
    for bus in buses:
        node=tree
        for scope in bus['cell'].split('/'):node=node.setdefault(scope,{})
        node['__var__']='$var wire 64 '+bus['identifier']+' Q [63:0] $end\n'
    def emit(node):
        text=node.get('__var__','')
        for name,child in node.items():
            if name!='__var__':text+='$scope module '+name+' $end\n'+emit(child)+'$upscope $end\n'
        return text
    count=collections.Counter();event_hash=hashlib.sha256()
    with Path(source).open() as inp,Path(destination).open('x') as out:
        lines=[]
        for line in inp:
            lines.append(line)
            if '$enddefinitions' in line:break
        scale=re.search(r'\$timescale\s+(1|10|100)\s*(s|ms|us|ns|ps|fs)\s+\$end',''.join(lines))
        if not scale:raise ValueError('Missing VCD timescale')
        out.write('$timescale '+scale[1]+scale[2]+' $end\n$scope module tb_sram_q_overlay $end\n$scope module dut $end\n'+emit(tree)+'$upscope $end\n$upscope $end\n$enddefinitions $end\n#0\n')
        for line in inp:
            text=line.strip();fields=text.split()
            if not text:continue
            if text.startswith('#') or text in ('$dumpvars','$dumpall','$dumpon','$dumpoff','$end'):out.write(line)
            elif text[0] in 'bB' and len(fields)==2 and fields[1] in ids:
                if not re.fullmatch('[01xXzZ]{64}',fields[0][1:]):raise ValueError('SRAM source vector is not normalized')
                out.write(line);count[fields[1]]+=1;event_hash.update(line.encode())
            elif text[0] in '01xXzZ' and text[1:] in ids:raise ValueError('Scalar source for SRAM bus')
    if set(count)!=ids:raise ValueError('SRAM outputs lack measured events')
    return {'buses':buses,'selected_vectors':24,'selected_bits':1536,'selected_event_count':sum(count.values()),
        'selected_event_sha256':event_hash.hexdigest(),'overlay_sha256':sha(destination),
        'method':'Exact RTL rdata_o events at verified mapped Q paths; no gate/SDF simulation'}

def wrapper_contract(stage,binding):
    name='rtl/memory/fp16_group_hssram.sv'
    if name not in binding['source_sha256']:raise ValueError('SRAM wrapper is absent from RTL binding')
    text=(stage/name).read_text();compact=re.sub(r'\s+','',text)
    required=['.A(addr_i)',".BWEB(we_i?{64{1'b0}}:{64{1'b1}})",'.WEB(~we_i)',
              '.CEB(~en_i)',"assignmacro_addr={1'b0,addr_i};",'.en_i(en_i)','.we_i(we_i)','.addr_i(macro_addr)']
    if any(token not in compact for token in required):raise ValueError('Bound SRAM wrapper no longer matches event transform contract')
    return {'source':name,'sha256':sha(stage/name),'A':'{0, group.addr_i[4:0]}','CEB':'~en_i',
            'WEB':'~we_i','BWEB':'we_i ? 64 zeros : 64 ones','constant_sleep_pins':'SD=0, SLP=0'}

def bus_source(entries,path,width):
    if entries.get(path,(0,None))[0]==width:return {'width':width,'vector':entries[path][1],'path':path}
    bits=[]
    for bit in range(width):
        row=entries.get(path+'[%d]'%bit)
        if row is None or row[0]!=1:raise ValueError('Missing/wrong-width actual SRAM input: '+path)
        bits.append(row[1])
    return {'width':width,'bits_lsb_first':bits,'path':path}

def source_value(source,values):
    if 'vector' in source:return values.get(source['vector'],'x'*source['width'])
    return ''.join(values.get(identity,'x') for identity in reversed(source['bits_lsb_first']))

def control_events(source,destination,measured):
    """Transform real RTL events at unchanged timestamps; never set toggle guesses.
    Averaged RTL activity uses the settled value at a timestamp. Inversion maps
    both X and Z to X, matching Verilog ~ and the mask's conditional expression.
    """
    entries,_=header(source);scale,tick_ns=vcd_scale(source);banks={};sources=[]
    for bank in range(2):
        prefix=ACTIVITY_ROOT+'/u_frontend/gen_replay_sram[%d]/u_group_sram/'%bank
        banks[str(bank)]={name:bus_source(entries,prefix+name,width) for name,width in [('en_i',1),('we_i',1),('addr_i',5)]}
        sources.extend(banks[str(bank)].values())
    clock=bus_source(entries,ACTIVITY_ROOT+'/clk',1);sources.append(clock)
    widths={}
    for item in sources:
        for identity,width in ([(item['vector'],item['width'])] if 'vector' in item else [(i,1) for i in item['bits_lsb_first']]):
            if identity in widths and widths[identity]!=width:raise ValueError('Conflicting source identifier widths')
            widths[identity]=width
    begin=Decimal(str(measured['start_ns']))/tick_ns;end=Decimal(str(measured['stop_ns']))/tick_ns
    if begin!=begin.to_integral_value() or end!=end.to_integral_value():raise ValueError('Nonintegral VCD window')
    begin=int(begin);end=int(end);duration=end-begin
    if duration<=0:raise ValueError('Empty VCD window')
    values={};time_tick=0;previous_clock='x';last_emitted={};started=False;pending=False;last_timestamp=None
    stats={str(b):{'writes':0,'reads':0,'idle':0,'unknown_edges':0,'clock_edges':0,
        'p1_ticks':{p:[0]*w for p,w in [('A',6),('BWEB',64),('CEB',1),('WEB',1)]},
        'unknown_ticks':{p:[0]*w for p,w in [('A',6),('BWEB',64),('CEB',1),('WEB',1)]},
        'transitions':{p:[0]*w for p,w in [('A',6),('BWEB',64),('CEB',1),('WEB',1)]}} for b in range(2)}
    def derived():
        result={}
        for bank,signals in banks.items():
            en=source_value(signals['en_i'],values);we=source_value(signals['we_i'],values)
            invert=lambda bit:'1' if bit=='0' else '0' if bit=='1' else 'x'
            result[bank]={'A':'0'+source_value(signals['addr_i'],values),
                'CEB':invert(en),'WEB':invert(we),'BWEB':invert(we)*64}
        return result
    def emit(out):
        nonlocal previous_clock
        actual=derived();clk=source_value(clock,values)
        # Previous timestamp's held controls are the operation sampled on a rise.
        if begin<=time_tick<end and previous_clock=='0' and clk=='1':
            for bank in banks:
                row=stats[bank];row['clock_edges']+=1
                en=last_emitted.get((bank,'CEB'),'x');we=last_emitted.get((bank,'WEB'),'x')
                if en=='1':row['idle']+=1
                elif en=='0' and we in ('0','1'):row['writes' if we=='0' else 'reads']+=1
                else:row['unknown_edges']+=1
        previous_clock=clk
        for bank,pins in actual.items():
            for pin,value in pins.items():
                old=last_emitted.get((bank,pin))
                if old==value:continue
                if begin<=time_tick<end and old is not None:
                    for bit,(left,right) in enumerate(zip(reversed(old),reversed(value))):
                        if left in '01' and right in '01' and left!=right:stats[bank]['transitions'][pin][bit]+=1
                identity='b'+bank+'_'+pin
                out.write((value+identity if len(value)==1 else 'b'+value+' '+identity)+'\n')
                last_emitted[(bank,pin)]=value
    def interval(next_tick):
        ticks=min(next_tick,end)-max(time_tick,begin)
        if ticks<=0:return
        for bank in banks:
            for pin,width in [('A',6),('BWEB',64),('CEB',1),('WEB',1)]:
                value=last_emitted.get((bank,pin),'x'*width)
                for bit,char in enumerate(reversed(value)):
                    if char=='1':stats[bank]['p1_ticks'][pin][bit]+=ticks
                    elif char!='0':stats[bank]['unknown_ticks'][pin][bit]+=ticks
    with source.open() as inp,destination.open('x') as out:
        for line in inp:
            if line.split()[:1]==['$enddefinitions']:break
        else:raise ValueError('Missing VCD definitions')
        out.write('$timescale '+scale+' $end\n$scope module tb_sram_control_overlay $end\n$scope module dut $end\n')
        tree={}
        for bank in range(2):
            for word in range(12):
                cell='u_frontend/gen_replay_sram_%d__u_group_sram/gen_payload_768_gen_words_%d__u_word/gen_64_u_sram'%(bank,word)
                node=tree
                for piece in cell.split('/'):node=node.setdefault(piece,{})
                node['__vars__']=[]
                for pin,width in [('A',6),('BWEB',64),('CEB',1),('WEB',1)]:
                    node['__vars__'].append('$var wire %d b%d_%s %s%s $end\n'%(width,bank,pin,pin,' [%d:0]'%(width-1) if width>1 else ''))
        def emit_tree(node):
            out.write(''.join(node.get('__vars__',[])))
            for name,child in node.items():
                if name=='__vars__':continue
                out.write('$scope module '+name+' $end\n');emit_tree(child);out.write('$upscope $end\n')
        emit_tree(tree)
        out.write('$upscope $end\n$upscope $end\n$enddefinitions $end\n#0\n')
        for line in inp:
            text=line.strip()
            if not text:continue
            if text.startswith('#'):
                next_tick=int(text[1:])
                if next_tick<time_tick:raise ValueError('VCD timestamps decrease')
                if next_tick!=time_tick:
                    if pending or not started:emit(out);started=True
                    interval(next_tick);time_tick=next_tick;pending=False
                    out.write('#%d\n'%time_tick)
                last_timestamp=next_tick
            elif text[0] in '01xXzZ':
                identity=text[1:]
                if identity in widths:
                    if widths[identity]!=1:raise ValueError('Scalar event for vector source')
                    values[identity]=text[0].lower();pending=True
            elif text[0] in 'bB':
                fields=text.split()
                if len(fields)!=2:raise ValueError('Malformed VCD vector')
                identity=fields[1]
                if identity in widths:
                    value=fields[0][1:].lower();width=widths[identity]
                    if not re.fullmatch('[01xz]{%d}'%width,value):raise ValueError('Source VCD vector not normalized')
                    values[identity]=value;pending=True
        if pending:emit(out)
    if last_timestamp is None or last_timestamp<end:raise ValueError('Incomplete control event measurement window')
    expected=int(Decimal(str(measured['duration_ns']))/Decimal(str(measured['nominal_clock_ns'])))
    for bank,row in stats.items():
        if row['clock_edges']!=expected or row['unknown_edges']:raise ValueError('SRAM control clock/known-operation coverage incomplete')
        for pin in row['unknown_ticks']:
            if any(row['unknown_ticks'][pin]):raise ValueError('Unknown SRAM input activity in measurement window: bank'+bank+'/'+pin)
        row['p1']={pin:[v/duration for v in ticks] for pin,ticks in row['p1_ticks'].items()}
        row['toggle_per_ns']={pin:[v/measured['duration_ns'] for v in counts] for pin,counts in row['transitions'].items()}
    for kind in ('writes','reads'):
        if sum(row[kind] for row in stats.values())!=measured['external_accepted_beats']:raise ValueError('SRAM '+kind+' total differs from bound workload')
    return {'banks':stats,'window':measured,'source_paths':banks,'selected_macro_count':24,'selected_pin_bits':1728,
        'overlay_sha256':sha(destination),'source_sha256':sha(source),'timescale':scale,
        'method':'Actual RTL group input events; original timestamps; known wrapper inversion/address extension/mask replication; no manual toggle assignment',
        'power_activity_accepted':False,'physical_implementation_run':False}

def compare_snapshots(directory,left,right,count):
    tables=[]
    for name in (left,right):
        with (directory/name).open() as f:rows=list(csv.DictReader(f,delimiter='\t'))
        if len(rows)!=count or len({r['object'] for r in rows})!=count:raise ValueError('Incomplete protected activity table: '+name)
        tables.append({r['object']:r for r in rows})
    if set(tables[0])!=set(tables[1]):raise ValueError('Protected activity object set differs')
    for name,row in tables[0].items():
        other=tables[1][name]
        if row['source'].casefold()!=other['source'].casefold():raise ValueError('Protected source changed: '+name)
        for key in ('toggle_rate','static_probability'):
            a,b=float(row[key]),float(other[key])
            if not math.isfinite(a) or not math.isfinite(b) or not math.isclose(a,b,rel_tol=1e-6,abs_tol=1e-9):raise ValueError('Protected activity changed: '+name+'/'+key)
    return count

def validate_control_activity(directory,proof):
    compare_snapshots(directory,'control_primary_before.tsv','control_primary_after.tsv',(sum(PRIMARY_WIDTHS.values())+1560))
    compare_snapshots(directory,'control_before_q.tsv','control_after_q.tsv',1728)
    with (directory/'sram_pin_activity.tsv').open() as f:rows=list(csv.DictReader(f,delimiter='\t'))
    seen=set();sources=collections.Counter();max_difference=0.;duration=proof['window']['duration_ns']
    tolerance=2./duration+2e-6;probability_tolerance=min(.001,tolerance)
    for row in rows:
        match=re.search(r'gen_replay_sram_([01])__.*gen_words_(10|11|[0-9])__',row['cell'])
        pin=re.fullmatch(r'(A|BWEB)\[([0-9]+)\]|(CEB|WEB)',row['pin'].rsplit('/',1)[-1])
        if not pin:continue
        if not match:raise ValueError('Unexpected SRAM control target')
        bank,word=match.groups();group=pin[1] or pin[3];bit=int(pin[2] or 0);identity=(bank,word,group,bit)
        if identity in seen:raise ValueError('Duplicate SRAM control pin')
        seen.add(identity);source=row['source'].casefold();sources[source]+=1
        if source!='file' and not (group=='A' and bit==5 and source in ('implied','propagated')):raise ValueError('Actual SRAM control pin is not file annotated: '+row['pin'])
        expected=proof['banks'][bank];p1=float(row['static_probability']);toggle=float(row['toggle_rate'])
        if not math.isfinite(p1) or not math.isfinite(toggle) or not 0<=p1<=1 or toggle<0:raise ValueError('Invalid SRAM activity')
        diff=abs(p1-expected['p1'][group][bit]);max_difference=max(max_difference,diff)
        if diff>probability_tolerance:raise ValueError('SRAM pin probability differs from actual event duty: '+row['pin'])
        # PT's time unit is checked against the file-annotated 1ns clock, below.
        if abs(toggle-expected['toggle_per_ns'][group][bit])>tolerance:raise ValueError('SRAM pin toggle differs from actual events: '+row['pin'])
    expected_set={(str(b),str(w),g,i) for b in range(2) for w in range(12) for g,n in [('A',6),('BWEB',64),('CEB',1),('WEB',1)] for i in range(n)}
    if seen!=expected_set:raise ValueError('Expected all 1728 SRAM address/control/mask bits')
    clocks=[row for row in rows if row['pin'].endswith('/CLK')]
    if len(clocks)!=24 or any(row['source'].casefold()!='file' or abs(float(row['toggle_rate'])-2./proof['window']['nominal_clock_ns'])>tolerance for row in clocks):raise ValueError('Clock activity does not establish toggle/time units')
    return {'status':'SRAM_CONTROL_EVENTS_MATCH_PT','target_bits':1728,'sources':dict(sources),
        'max_absolute_probability_difference':max_difference,'probability_tolerance':probability_tolerance,'toggle_tolerance':tolerance,
        'primary_D_CLK_guard_bits':(sum(PRIMARY_WIDTHS.values())+1560),'controls_preserved_during_Q_overlay':1728,'power_activity_accepted':False}

def pin_summary(directory):
    with (directory/'sram_pin_activity.tsv').open() as f:rows=list(csv.DictReader(f,delimiter='\t'))
    groups=collections.defaultdict(collections.Counter);q=set()
    for row in rows:
        if any('QUERY_ERROR' in str(v) for v in row.values()):raise ValueError('SRAM pin activity query error')
        pin=row['pin'].rsplit('/',1)[-1];group=pin.split('[',1)[0]
        groups[group][row['source'].casefold()]+=1
        rate=float(row['toggle_rate']);prob=float(row['static_probability'])
        if not math.isfinite(rate) or rate<0 or not math.isfinite(prob) or not 0<=prob<=1:raise ValueError('Invalid SRAM activity')
        if group=='Q':q.add(row['pin'])
    if len(q)!=1536 or groups['Q']!={'file':1536}:raise ValueError('All 1536 SRAM Q pins must have measured file activity')
    return {k:dict(v) for k,v in groups.items()}

def inspect_sim(text,architecture,rc,errors):
 marker='SIXWAY_E2E_VARIANT_PASS architecture=%s epochs=2 groups=72 final_lane_checks=94208'%architecture
 pat=r'^SIXWAY_EPOCH_PASS epoch=(\d+) accepted=(\d+) frontend=(\d+) packets=(\d+) tiles=(\d+) lanes=(\d+) cycles=(\d+)\s*$'
 epochs=[tuple(map(int,m)) for m in re.findall(pat,text,re.M)]
 passed=rc==0 and not errors and marker in text.splitlines() and 'SIXWAY_CLEAR_PASS partial_bank_abort=1 nonfinal_cacc_abort=1' in text.splitlines() and len(epochs)==2
 passed=passed and [e[0] for e in epochs]==[0,1] and all(e[1:6]==(2304,2304,72,23,47104) for e in epochs)
 if architecture=='BSDiT':passed=passed and bool(re.search(r'^SIXWAY_BSDIT_BRIDGE_PASS accepted=256 chunks=64 stalled_cycles=[1-9][0-9]*\s*$',text,re.M))
 return passed,epochs

def observers(architecture):
 records=[]
 def add(path,width):records.append({'path':SIM_TOP+'/dut/'+path,'width':width,'observer':'power_word_%d'%len(records)})
 for name,count,width in [('bank_state',2,2),('sram_rdata',2,768),('bank_final_kgroup',2,1),('bank_metadata_ready',2,1),('current_abs_bits',16,15),('current_abs_fixed',16,40),('stat_sum_abs',16,46),('stat_max_abs',16,40),('stat_max_bits',16,15),('stats_abs_fixed_q',16,40),('stats_abs_bits_q',16,15),('finalize_sum_abs',16,46),('finalize_max_abs',16,40),('finalize_max_bits',16,15)]:
  for i in range(count):add('u_frontend/'+name+'[%d]'%i,width)
 for name,width in [('bank_mode',1),('bank_act_scale_exp_e1',8),('bank_act_scale_exp_e2',8),('bank_weight_scale_exp',8)]:
  for bank in range(2):
   for i in range(128 if name=='bank_weight_scale_exp' else 16):add('u_frontend/'+name+'[%d][%d]'%(bank,i),width)
 for name,count,width in [('cacc_reg',256,32),('group_reg',256,16),('act_scale_reg',16,8),('weight_scale_reg',16,8),('selected_group_acc',8,16),('selected_group_exp',8,10),('aligned_increment',8,32),('align_precision_lost',8,1),('align_saturated',8,1),('add_wide',8,33),('accumulated_value',8,32),('add_saturated',8,1),('convert_value_q',8,32),('converted_fp16',8,16)]:
  for tile in range(8):
   prefix = 'u_branch%d/gen_tiles[%d]/u_tile/u_dequant/' % (tile // 4, tile % 4)
   for i in range(count):add(prefix+name+'[%d]'%i,width)
 return records

def render_tb(stage,record,words):
 text=(stage/'tb'/(record['tb']+'.sv')).read_text();old='module '+record['tb']+';';require(text.count(old)==1,'Unexpected bound TB module')
 text=text.replace(old,'module '+SIM_TOP+';',1)
 start='    // ACTIVITY_WINDOW_START';require(text.count(start)==1,'Missing capture start boundary')
 text=text.replace(start,start+'\n  if(e==0) begin $display("SIXWAY_POWER_START_NS=%0.3f",$realtime);$dumpon;end')
 stop='    $display("SIXWAY_EPOCH_PASS';require(text.count(stop)==1,'Missing capture stop boundary')
 text=text.replace(stop,'  if(e==0) begin $display("SIXWAY_POWER_STOP_NS=%0.3f",$realtime);$dumpoff;end\n'+stop)
 declarations=[]
 for word in words:
  path=word['path'].split('/',1)[1].replace('/','.')
  declarations.append('wire [%d:0] %s = %s;\ninitial if($bits(%s)!=%d) $fatal(1,"observer width %s");'%(word['width']-1,word['observer'],path,path,word['width'],word['observer']))
 tracing='\n'+'\n'.join(declarations)+'\ninitial begin\n $dumpfile("activity.vcd");\n $dumpvars(0,dut);\n'+''.join(' $dumpvars(0,%s);\n'%w['observer'] for w in words)+' $dumpoff;\nend\n'
 # BSDiT also contains an independent bridge-checker module after the main TB.
 end=text.index('endmodule');return text[:end]+tracing+text[end:]

def measurement(text,epochs):
 starts=re.findall(r'^SIXWAY_POWER_START_NS=([0-9.]+)\s*$',text,re.M);stops=re.findall(r'^SIXWAY_POWER_STOP_NS=([0-9.]+)\s*$',text,re.M)
 require(len(starts)==len(stops)==1,'Missing/duplicate finite-workload window')
 begin,end=Decimal(starts[0]),Decimal(stops[0]);duration=end-begin
 require(begin>=0 and 2000<duration<35000,'Invalid activity window')
 require(Decimal(epochs[0][6])==duration,'Window duration differs from epoch0 clock count')
 return {'start_ns':float(begin),'stop_ns':float(end),'duration_ns':float(duration),'nominal_clock_ns':1.0,'groups':72,'final_tiles':23,'external_accepted_beats':2304,'output_lane_checks_per_variant':47104,'logical_macs':4718592,'scope':'Complete epoch0 finite stream with startup/drain and backpressure; epoch1 and abort probes excluded.'}

def verify_file_table(hashes):
 for path,digest in hashes.items():require(sha(path)==digest,'Saved activity or input changed: '+path)

def capture(report,previous,stage,record,words,dc,env,run_tool):
 text=render_tb(stage,record,words);testbench=report/(SIM_TOP+'.sv');testbench.write_text(text);write_json(report/'observers.json',words)
 if previous is not None and (previous/'capture_complete.json').is_file():
  meta=load_json(previous/'capture_complete.json');require(meta['testbench_sha256']==sha(testbench) and meta['architecture']==record['architecture'],'Previous capture TB/architecture differs')
  with_progress('Capture integrity '+record['architecture'],verify_file_table,meta['artifacts_sha256'])
  raw=Path(meta['raw_vcd']);log=Path(meta['stdout_log']);native=Path(meta['native_log']);rc=meta['exit_code'];print(record['architecture']+' reuse accepted four-state capture',flush=True)
 else:
  (report/'vectors').symlink_to(stage/'vectors',target_is_directory=True)
  command=['irun','-64bit','-sv','-timescale','1ns/1ps','-access','+rwc','-top',SIM_TOP,'-incdir',str(stage/'vectors'),'-nclibdirname',str(report/'irun_work'),'-logfile',str(report/'irun.log')]+[str(stage/n) for n in RTL]+[str(testbench)]
  rc=run_tool(command,report,report/'irun_stdout.log','irun '+record['architecture'],env);raw=report/'activity.vcd';log=report/'irun_stdout.log';native=report/'irun.log'
 errors,_=dc.diagnostic([log,native]);log_text=log.read_text(errors='replace');passed,epochs=inspect_sim(log_text,record['architecture'],rc,errors)
 require(passed,'Four-state capture rejected: '+str(errors[:3])+'; tail='+repr(log_text.splitlines()[-6:]))
 measured=measurement(log_text,epochs);require(raw.is_file() and raw.stat().st_size>1000,'Missing captured VCD')
 meta={'architecture':record['architecture'],'testbench_sha256':sha(testbench),'raw_vcd':str(raw),'stdout_log':str(log),'native_log':str(native),'exit_code':rc,'window':measured,'artifacts_sha256':with_progress('Capture checksum '+record['architecture'],lambda:{str(p):sha(p) for p in (testbench,raw,log,native)})}
 write_json(report/'capture_complete.json',meta);write_json(report/'window.json',measured)
 print(record['architecture']+' four-state capture PASS checks=94208; measured groups=72 lanes=47104 duration_ns='+str(measured['duration_ns']),flush=True)
 return raw,measured,meta

def prepare_activity(report,previous,raw,words,measured):
 if previous is not None and (previous/'activity_complete.json').is_file():
  meta=load_json(previous/'activity_complete.json');require(meta['window']==measured and meta['raw_vcd_sha256']==sha(raw),'Previous activity window/source differs')
  require(meta['observers']==words,'Previous observer inventory differs')
  with_progress('Prepared activity integrity',verify_file_table,meta['artifacts_sha256']);write_json(report/'activity_complete.json',meta)
  print('Reusing verified prepared activity, including SRAM control/Q events',flush=True);return meta
 prepared=report/'activity.words.vcd';normalized=report/'input.normalized.vcd';isolated=report/'rtl_activity.vcd';qfile=report/'sram_q.vcd';control=report/'sram_controls.vcd'
 word_proof=with_progress('Packed observer binding',prepare_words,raw,prepared,words)
 norm=with_progress('VCD vector normalization',normalize_vcd,prepared,normalized)
 isolation=with_progress('DUT activity and primary/clock audit',isolate_variant_vcd,normalized,isolated,0,measured)
 qproof=with_progress('SRAM read-output event mapping',sram_overlay,normalized,qfile,0)
 controls=with_progress('SRAM address/enable/write event mapping',control_events,isolated,control,measured)
 meta={'window':measured,'raw_vcd_sha256':sha(raw),'observers':words,'observer_binding':word_proof,'normalization':norm,'variant_vcd':isolation,'sram_q_binding':qproof,'sram_control_binding':controls,
  'files':{'rtl':str(isolated),'q':str(qfile),'controls':str(control)},'artifacts_sha256':with_progress('Prepared waveform checksums',lambda:{str(p):sha(p) for p in (prepared,normalized,isolated,qfile,control)})}
 write_json(report/'activity_complete.json',meta)
 for bank,row in controls['banks'].items():print('  bank%s writes=%d reads=%d unknown=%d'%(bank,row['writes'],row['reads'],row['unknown_edges']),flush=True)
 return meta

def guard_q_inputs(report):
 return compare_snapshots(report,'q_overlay_inputs_before.tsv','q_overlay_inputs_after.tsv',sum(PRIMARY_WIDTHS.values())+1560)

def scope_power(report,record,measured,power):
 expected=record['scopes'];sums={s:{'cell_area':0.0,'known_internal_mw':0.0,'known_switching_mw':0.0,'known_leakage_mw':0.0,'known_total_mw':0.0,'missing_power_cells':0,'leaf_cells':0} for s in ('sa_only','backend')}
 known={s:{m:0.0 for m in ('internal','switching','leakage','total')} for s in sums};missing={s:collections.Counter() for s in sums};examples=[];seen=set()
 with (report/'leaf_cells.tsv').open() as stream:
  for row in csv.DictReader(stream,delimiter='\t'):
   require(row['cell'] not in seen,'Duplicate power leaf');seen.add(row['cell'])
   area=float(row['area']);require(math.isfinite(area) and area>=0,'Invalid leaf area')
   values={}
   for metric in ('internal','switching','leakage','total'):
    value=row[metric].strip()
    if not value:values[metric]=None
    else:
     value=float(value);require(math.isfinite(value) and value>=0,'Invalid leaf power');values[metric]=value
   bad=[k for k,v in values.items() if v is None]
   if bad and len(examples)<8:examples.append({'cell':row['cell'],'reference':row['reference'],'missing':bad})
   require(row['backend']=='1' and row['sa_only'] in ('0','1'),'Invalid power scope membership')
   for scope in (('backend','sa_only') if row['sa_only']=='1' else ('backend',)):
    sums[scope]['cell_area']+=area;sums[scope]['leaf_cells']+=1;sums[scope]['missing_power_cells']+=bool(bad)
    for key,val in values.items():
     if val is None:missing[scope][key]+=1
     else:known[scope][key]+=val
 for scope,summary in sums.items():
  require(math.isclose(summary['cell_area'],expected[scope]['cell_area'],rel_tol=1e-8,abs_tol=.01),'Power/area scope differs: '+scope)
  require(summary['leaf_cells']==expected[scope]['leaf_cells'],'Power/area leaf count differs: '+scope)
  for key,val in known[scope].items():
   unit=power['leakage_unit_mw'] if key=='leakage' else power['dynamic_unit_mw'];summary['known_'+key+'_mw']=val*unit
   summary[key+'_mw']=None if missing[scope][key] else val*unit
  summary['missing_metric_counts']=dict(missing[scope]);summary['area_per_physical_pe']=summary['cell_area']/2048
  summary['known_modeled_energy_pj_per_logical_mac']=summary['known_total_mw']*measured['duration_ns']/4718592
  summary['energy_pj_per_logical_mac']=None if missing[scope]['total'] else summary['known_modeled_energy_pj_per_logical_mac']
 return sums,examples

def summarize(report,record,rc,activity,dc):
 result={'architecture':record['architecture'],'status':'REMAINING_ACTIVITY_POWER_BLOCKED','physical_implementation_run':False,'power_activity_accepted':False,'algorithm_accuracy_accepted':False,'full_sixway_breakdown_ready':False,'hold_reset_review_pending':True,'timing_coverage_review_pending':True,'functional_activity_review_pending':True,'failures':[]}
 errors,warnings=dc.diagnostic([report/'pt_power.log']+sorted(report.glob('*.rpt')));result['failures'].extend(errors[:8])
 result['warning_ids']=dict(collections.Counter((re.findall(r'\(([A-Za-z][A-Za-z0-9_-]*-\d+)\)',line) or ['NO_ID'])[-1] for line in warnings))
 try:
  require(rc==0,'PT exit='+str(rc));require(not errors,'PT error diagnostics remain')
  require(bool(re.search(r'^SIXWAY ACTIVITY POWER GENERATED query_errors=0\s*$',(report/'pt_power.log').read_text(errors='replace'),re.M)),'Missing PT power completion marker')
  metrics=load_json(report/'metrics.json');require(metrics['query_errors']==0 and metrics['mapping_count']==1536 and metrics['sram64_count']==24 and metrics['clock_leaf_connections']>=2,'Incomplete PT SRAM/query/clock evidence')
  require(math.isfinite(metrics['setup_slack_ns']) and abs(metrics['setup_slack_ns']-record['setup_slack_ns'])<=1e-5,'Nominal timing result changed')
  cov=coverage((report/'pt_switching.rpt').read_text());power=power_summary((report/'pt_power.rpt').read_text())
  require(cov.get('Primary Input',{}).get('file_count')==sum(PRIMARY_WIDTHS.values()) and cov['Primary Input']['file_percent']==100,'All primary inputs must have file activity')
  require(set(cov)=={'Nets','Primary Input','Memory','Combinational'} and not any(x['not_annotated_count'] for x in cov.values()),'Incomplete activity annotation categories')
  require({'switching_mw','internal_mw','leakage_mw','reported_total_mw','dynamic_unit_mw','leakage_unit_mw'}<=set(power),'Missing power units/values')
  require(all(math.isfinite(x) and x>=0 for x in power.values()),'Invalid power values')
  audit=summarize_default_audit(report,cov);pins=pin_summary(report);guard_q_inputs(report);control=validate_control_activity(report,activity['sram_control_binding'])
  require(audit['review_required_net_count']==0,'Functional loads retain default activity: '+str(audit['review_required_net_count']))
  scopes,missing=scope_power(report,record,activity['window'],power)
  result.update(metrics=metrics,coverage=cov,power_mw=power,default_net_audit=audit,sram_pin_sources=pins,sram_control_validation=control,scopes=scopes,missing_leaf_power_examples=missing,
   window=activity['window'],activity_power_analyzed=True,status='REMAINING_ACTIVITY_POWER_REPORT_CHECK_PASS')
 except (OSError,ValueError,KeyError,TypeError) as error:result['failures'].append(str(error))
 return result
