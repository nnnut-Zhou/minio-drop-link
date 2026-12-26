import React,{useEffect,useLayoutEffect,useId,useRef,useState} from 'react';
import {createRoot} from 'react-dom/client';
import {createPortal} from 'react-dom';
import {invoke} from '@tauri-apps/api/core';
import {listen} from '@tauri-apps/api/event';
import brand from './brand.svg';
import {HistoryPage,HistoryRows} from './History.jsx';
import {TemplateManager} from './TemplateManager.jsx';
import './style.css';

const strings={system:'跟随系统',light:'浅色',dark:'暗色',ask:'询问',exit:'退出软件',background:'转入后台',off:'关闭',on:'开启',na:'仅安装版支持'};
const initial={selectedTemplate:null,explorerDefaultTemplateId:null,alwaysOnTop:false,templates:[],closeBehavior:'ask',theme:'system',installed:false,startup:false,glass:false};
const empty={templateId:null,name:'',upload:'',download:'',access:'',secret:'',bucket:'',prefix:''};

const rails={queued:'等待上传',uploading:'正在上传',uploaded:'已上传',signing:'正在生成链接',complete:'已生成链接',uncertain:'上传结果未确认',sourceChanged:'源文件已更改',skipped:'未上传',failed:'上传失败'};
const drawn={eye:'M2 12s3.7-5 10-5 10 5 10 5-3.7 5-10 5-10-5-10-5Zm13 0a3 3 0 1 1-6 0 3 3 0 0 1 6 0Z',eyeOff:'M3 4l18 16M9 7.4A11.8 11.8 0 0 1 12 7c6.3 0 10 5 10 5a14 14 0 0 1-2.5 2.7M15 16.6A11.8 11.8 0 0 1 12 17c-6.3 0-10-5-10-5a14 14 0 0 1 3.6-3.5',template:"M3 7h7l2 2h9v10H3zM3 7V5h7l2 2h7",pin:'M16 3l5 5-2 2-2-1-4 4 1 3-2 2-3-3-5 5m5-5-3-3 2-2 3 1 4-4-1-2z',upload:'M12 16V4m-5 5 5-5 5 5M5 14v5h14v-5',activity:'M12 15V5m-4 4 4-4 4 4M4 16v3h16v-3m-12 0h2m2 0h2m2 0h1',settings:'M12 3v2m0 14v2M3 12h2m14 0h2M5.6 5.6 7 7m10 10 1.4 1.4m0-12.8L17 7M7 17l-1.4 1.4M16 12a4 4 0 1 1-8 0 4 4 0 1 1 8 0Z',minus:'M5 12h14',close:'m6 6 12 12m0-12L6 18',down:'m6 9 6 6 6-6',back:'m13 6-6 6 6 6m-5-6h11',copy:'M8 8h11v12H8zM5 16V4h10',retry:'M19 10a7 7 0 1 0-2 8m-2-8h4V6',trash:'M4 7h16M9 7V4h6v3M6 7l1 13h10l1-13M10 11v5m4-5v5',check:'m5 12 4 4L19 6',stop:'M7 7h10v10H7z',link:'M11 6h7v7m0-7-8 8m7 1v4H5V7h4',info:'M12 11v5m0-8h.01M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0Z',history:'M21 12a9 9 0 1 1-2.7-6.4M21 4v5h-5m-4-2v5l3 2',verify:'M12 3l7 3v5c0 4-3 7-7 9-4-2-7-5-7-9V6zm-3 8 2 2 4-4'};
const Icon=({name})=><svg aria-hidden="true" width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round"><path d={drawn[name]}/></svg>;
const IconButton=({label,icon,onClick,...props})=><button {...props} type="button" title={props.title??label} aria-label={props['aria-label']??label} onClick={onClick}><Icon name={icon}/></button>;

function Choice({value,options,label,change,compact=false,disabled=false,icon,title}){
  const [phase,setPhase]=useState('closed'),[active,setActive]=useState(-1),[pos,setPos]=useState(null),[drawerFrom,setDrawerFrom]=useState(null);
  const phaseNow=useRef('closed'),button=useRef(null),list=useRef(null),scroll=useRef(null),id=useId();
  const selected=options.findIndex(o=>o.value===value);
  const open=phase==='open';
  const first=options.findIndex(o=>!o.disabled);
  const last=options.findLastIndex(o=>!o.disabled);
  const optionId=i=>id+'-opt-'+i;
  function close(restore=false){
    if(phaseNow.current!=='open')return;
    const next=window.matchMedia('(prefers-reduced-motion: reduce)').matches?'closed':'closing';
    if(next==='closing')setDrawerFrom(list.current?.getBoundingClientRect().height??null);
    phaseNow.current=next;
    if(restore&&!disabled)button.current?.focus({preventScroll:true});
    else if(document.activeElement===list.current)list.current?.blur();
    setPhase(next);
  }
  function show(preferred=selected){
    if(disabled||first<0)return;
    setActive(preferred>=0&&!options[preferred]?.disabled?preferred:first);
    const interrupted=phaseNow.current==='closing';
    setDrawerFrom(interrupted?(list.current?.getBoundingClientRect().height??null):null);
    if(!interrupted)setPos(null);
    phaseNow.current='open';setPhase('open');
  }
  function commit(i){
    const o=options[i];
    if(phaseNow.current!=='open'||!o||o.disabled)return;
    close(true);
    if(o.value!==value)change(o.value);
  }
  function key(e,onTrigger=false){
    if(e.key==='Tab'){
      // Keep normal tab order starting at the trigger, not at the portalled surface.
      if(phaseNow.current==='open')close(true);
      return;
    }
    const keys=['ArrowDown','ArrowUp','Home','End','Enter',' ','Escape'];
    if(!keys.includes(e.key)||e.key==='Escape'&&phaseNow.current!=='open')return;
    e.preventDefault();e.stopPropagation();
    if(e.key==='Escape'){close(true);return;}
    if(phaseNow.current!=='open'){
      show(e.key==='Home'?first:e.key==='End'?last:e.key==='ArrowUp'&&selected<0?last:selected);
      return;
    }
    if(e.key==='Enter'||e.key===' '){if(onTrigger)close(true);else commit(active);return;}
    if(e.key==='Home'){setActive(first);return;}
    if(e.key==='End'){setActive(last);return;}
    if(!options.length)return;
    const step=e.key==='ArrowDown'?1:-1;
    for(let k=1;k<=options.length;k++){
      const n=(Math.max(0,active)+step*k+options.length)%options.length;
      if(!options[n].disabled){setActive(n);break;}
    }
  }
  useLayoutEffect(()=>{
    if(!open)return;
    let frame=0;
    function place(){
      const trigger=button.current,body=scroll.current;
      if(!trigger||!body)return;
      const r=trigger.getBoundingClientRect(), margin=8, gap=4;
      // The two Home titlebar panels share the same shell-centered rail.
      // Normal form choices remain anchored to their own input.
      const homeShell=icon==='template'?trigger.closest('.shell[data-home="true"]'):null;
      const homeBounds=homeShell?.getBoundingClientRect();
      const homeHeader=homeShell?.querySelector('.titlebar')?.getBoundingClientRect();
      const homeGutter=homeShell?parseFloat(getComputedStyle(homeShell).getPropertyValue('--window-gutter')):0;
      const homeTop=homeHeader?.bottom;
      const clip=trigger.closest('.settings-scroll,.content')?.getBoundingClientRect();
      if(clip&&(r.bottom<=clip.top||r.top>=clip.bottom)){close(true);return;}
      const below=Math.max(0,window.innerHeight-margin-(homeTop??(r.bottom+gap)));
      const above=Math.max(0,r.top-margin-gap);
      const items=body.firstElementChild;
      if(!items)return;
      const wanted=Math.min(248,items.offsetHeight+2);
      const side=homeBounds||below>=wanted||below>=above?'down':'up';
      const height=Math.max(1,Math.floor(side==='down'?below:above));
      const width=homeBounds?Math.max(1,Math.min(286,homeShell.clientWidth-2*(Number.isFinite(homeGutter)?homeGutter:10))):Math.max(1,Math.min(icon?Math.max(r.width,205):r.width,window.innerWidth-margin*2));
      const left=homeBounds?(homeBounds.left+homeBounds.right-width)/2:Math.max(margin,Math.min(r.left,window.innerWidth-margin-width));
      const bottom=window.innerHeight-r.top+gap;
      const layout={width,left,'--drawer-height':Math.min(wanted,height)+'px',
        ...(side==='down'?{top:homeTop??(r.bottom+gap)}:{bottom})};
      setPos(prior=>prior?.side===side&&Object.keys(layout).every(k=>prior.layout[k]===layout[k])?prior:{side,layout});
    }
    function schedule(){if(!frame)frame=requestAnimationFrame(()=>{frame=0;place();});}
    function onScroll(event){
      const trigger=button.current, source=event.target;
      if(trigger&&(source===document||source===window||(source instanceof Element&&source.contains(trigger))))schedule();
    }
    function outside(e){if(!list.current?.contains(e.target)&&!button.current?.contains(e.target))close();}
    const observer=new ResizeObserver(schedule);
    if(button.current)observer.observe(button.current);
    if(scroll.current?.firstElementChild)observer.observe(scroll.current.firstElementChild);
    place();
    window.addEventListener('resize',schedule);
    window.addEventListener('scroll',onScroll,true);
    document.addEventListener('pointerdown',outside);
    return()=>{cancelAnimationFrame(frame);observer.disconnect();window.removeEventListener('resize',schedule);
      window.removeEventListener('scroll',onScroll,true);document.removeEventListener('pointerdown',outside);};
  },[open,options.length,icon]);
  const positioned=!!pos;
  useLayoutEffect(()=>{
    if(open&&positioned)list.current?.focus({preventScroll:true});
  },[open,positioned]);
  useLayoutEffect(()=>{
    if(!open||!scroll.current||active<0)return;
    const body=scroll.current,row=body.firstElementChild?.children[active];
    if(!row)return;
    const y=row.offsetTop, bottom=y+row.offsetHeight;
    if(y<body.scrollTop)body.scrollTop=y;
    else if(bottom>body.clientHeight+body.scrollTop)body.scrollTop=bottom-body.clientHeight;
  },[open,active,positioned]);
  useEffect(()=>{if(disabled)close();},[disabled]);
  useEffect(()=>{
    if(phase!=='closing')return;
    const finish=setTimeout(()=>{
      if(phaseNow.current==='closing'){phaseNow.current='closed';setPhase('closed');}
    },210);
    return()=>clearTimeout(finish);
  },[phase]);
  return <>
    <button type="button" ref={button} aria-label={label} aria-expanded={open} aria-haspopup="listbox"
      aria-controls={open?id:undefined} title={title} className={icon?'template-quick choice':compact?'route choice':'choice'} onKeyDown={e=>key(e,true)}
      disabled={disabled} onClick={()=>phaseNow.current==='open'?close(true):show()}>
      {icon?<Icon name={icon}/>:<><span>{options[selected]?.label||label}</span><Icon name="down"/></>}
    </button>
    {phase!=='closed'&&createPortal(
      <div ref={list} id={id} className={icon==='template'?'popup home-panel':'popup'} role="listbox" aria-label={label} tabIndex={-1}
        aria-activedescendant={open&&active>=0?optionId(active):undefined}
        aria-hidden={open?undefined:true} inert={open?undefined:true}
        data-state={phase} data-side={pos?.side||'down'} data-positioned={positioned}
        style={drawerFrom===null?pos?.layout:{...pos?.layout,'--drawer-from':drawerFrom+'px'}} onKeyDown={e=>key(e)}
        onAnimationEnd={e=>{
          if(e.target===e.currentTarget&&e.animationName==='choice-dismiss'&&phaseNow.current==='closing'){
            phaseNow.current='closed';setPhase('closed');
          }
        }}>
        <div className="popup-scroll" ref={scroll} role="presentation">
          <div className="popup-items" role="presentation">{options.map((o,i)=><div key={o.value} id={optionId(i)} role="option" aria-selected={o.value===value}
            aria-disabled={o.disabled||undefined} data-active={i===active} className="popup-option"
            onClick={()=>commit(i)}>
            <span>{o.label}</span>{o.value===value&&<Icon name="check"/>}
          </div>)}</div>
        </div>
      </div>,document.body)}
  </>;
}

const connectionResult={
  exists:'上传地址已连通，已确认桶存在。',
  missing:'上传地址已连通，但指定桶不存在。',
  denied:'服务器已响应，当前账号无权确认指定桶。',
  unreachable:'无法连接上传地址，请核对地址、网络或证书。',
  unknown:'未能确认连接或桶状态，请检查配置后重试。'
};
const connectionFields=['upload','access','secret','bucket'];

function compactSpeed(raw){
  const m=/^(\d+(?:\.\d+)?)\s*([KMGTPE]i?B|B)\/s$/.exec(raw||'');
  if(!m)return '';
  let value=Number(m[1]),unit=m[2];
  if(!Number.isFinite(value))return '';
  const base=unit.includes('i')?1024:1000;
  const units=base===1024?['B','KiB','MiB','GiB','TiB','PiB','EiB']:['B','KB','MB','GB','TB','PB','EB'];
  let ix=units.indexOf(unit);
  while(value>=base&&ix<units.length-1){value/=base;unit=units[++ix];}
  const digits=value>=100?0:value>=10?1:2;
  return new Intl.NumberFormat('en-GB',{useGrouping:false,maximumFractionDigits:digits}).format(value)+'\u202f'+unit+'/s';
}
function TransferLine({job,onCancel}){
  const signing=job?.phase==='signing'||job?.phase==='uploaded';
  const progress=signing?null:job?.progress;
  const value=Number.isFinite(progress?.percent)&&progress.percent>=0&&progress.percent<=100?progress.percent:null;
  const actualSpeed=compactSpeed(progress?.speed);
  const text=signing?'生成链接':job?.phase==='queued'?'准备中':null;
  const details=[job?.name,progress?.counters,progress?.speed,progress?.eta,text].filter(Boolean).join(' · ');
  return <div className="transfer-line" title={details||undefined} aria-label="当前传输">
    <strong className="transfer-name">{job?.name||'准备传输'}</strong>
    <IconButton className="tool transfer-cancel" icon="stop" label="取消当前批次" onClick={onCancel}/>
    <div className="transfer-stats">
      <span className="transfer-speed">{actualSpeed||text||(value===null?'等待进度':'')}</span>
      {value!==null&&<span className="transfer-value">{value<100?Math.floor(value):100}%</span>}
    </div>
    <div key={job?.id} className={'transfer-progress'+(value===null?' indeterminate':'')}
      role="progressbar" aria-label={signing?'生成下载链接':'上传进度'} aria-valuemin={0} aria-valuemax={100}
      aria-valuenow={value??undefined} aria-valuetext={value===null?(signing?'正在生成链接':'尚无可用进度'):undefined}>
      <span style={value===null?undefined:{transform:'scaleX('+value/100+')'}}/>
    </div>
  </div>;
}

function App(){
  const [prefs,setPrefs]=useState(initial),[jobs,setJobs]=useState({running:false,jobs:[],revision:0});
  const [page,setPageRaw]=useState(false),[edit,setEdit]=useState(empty),[fieldErrors,setFieldErrors]=useState({});
  const [error,setError]=useState(''),[notice,setNotice]=useState(''),[prompt,setPrompt]=useState('');
  const [errorPaused,setErrorPaused]=useState(false);
  const [drag,setDrag]=useState(false),[ready,setReady]=useState(false),[about,setAbout]=useState(null);
  const [defaultIssue,setDefaultIssue]=useState(''),[deleteConfirm,setDeleteConfirm]=useState(false),[deleting,setDeleting]=useState(false);
  const pinChanging=useRef(false);
  const flashTimer=useRef(),lastRevision=useRef(-1),lastQueueNotice=useRef(null),settingsFocus=useRef(null),modal=useRef(null);
  const aboutButton=useRef(null),aboutSequence=useRef(0),connectionRevision=useRef(0),connectionRunning=useRef(false);
  const [connection,setConnection]=useState(null),[connectionBusy,setConnectionBusy]=useState(false);
  const homeFlow=useRef(null),fitMain=useRef(null),fitState=useRef({wanted:null,sent:null,pending:false});
  const [transferOpen,setTransferOpen]=useState(false),transferPanelId=useId();
  const transferButton=useRef(null),transferPanel=useRef(null);
  const [home,setHome]=useState({records:[],nextCursor:null,clearedThrough:null,arrivals:[],arriveAtTop:false});
  const homeNow=useRef(home),homeRequest=useRef(0),clearInFlight=useRef(false),homeLoading=useRef(false),homeScroll=useRef(null),homeVisible=useRef(false);
  const [homeBusy,setHomeBusy]=useState(false),[clearingHome,setClearingHome]=useState(false);
  const [historyIssue,setHistoryIssue]=useState(false),[historyOpen,setHistoryOpen]=useState(false),[historyEpoch,setHistoryEpoch]=useState(0);
  const historyButton=useRef(null),historyHeading=useRef(null);
  const credentialRequest=useRef(0);
  const [credentials,setCredentials]=useState(null);
  const [revealedKeys,setRevealedKeys]=useState({});
  homeVisible.current=!page&&!historyOpen;
  function setPage(next){
    if(next!=='template'){
      connectionRevision.current++;setConnection(null);
      credentialRequest.current++;
      setCredentials(null);
      setRevealedKeys({});
      setEdit(empty);
      setFieldErrors({});
    }
    setPageRaw(next);
  }
  const connectionButton=useRef(null),connectionTitle=useId(),connectionDescription=useId();
  const dialogKind=prompt||(about?'about':page==='template'&&connection?'connection':'');
  const target=prefs.templates.find(t=>t.name===prefs.selectedTemplate);
  function apply(x){setPrefs(x);setReady(true);}
  function flash(n,duration=1250){clearTimeout(flashTimer.current);setNotice(n);flashTimer.current=setTimeout(()=>setNotice(''),duration);}
  async function execute(name,p,args={}){try{const r=await invoke(name,args);if(p)p(r);return true;}catch(e){setError(String(e));return false;}}
  async function togglePin(){
    if(!ready||pinChanging.current)return;
    pinChanging.current=true;
    try{await execute('set_always_on_top',alwaysOnTop=>setPrefs(current=>({...current,alwaysOnTop})),{value:!prefs.alwaysOnTop});}
    finally{pinChanging.current=false;}
  }
  function receive(result){
    if(result==='setup'){setPage('templates');return;}
    if(result==='queued'){setError('');flash('已加入队列');}
  }
  useEffect(()=>{
    if(!error){setErrorPaused(false);return;}
    if(errorPaused)return;
    const timer=setTimeout(()=>setError(''),6400);
    return()=>clearTimeout(timer);
  },[error,errorPaused]);
  function dismissPrompt(){setPrompt('');}
  function openPrefs(){setError('');setPage('settings');}
  function openTemplate(t){
    connectionRevision.current++;setConnection(null);
    const request=++credentialRequest.current;
    const id=t?.templateId;
    setDeleteConfirm(false);setFieldErrors({});setError('');
    setRevealedKeys({});
    setEdit({...empty,...t,access:'',secret:''});
    setCredentials(id?{id,status:'loading'}:null);
    setPage('template');
    if(!id)return;
    invoke('template_credentials',{id}).then(result=>{
      if(request!==credentialRequest.current)return;
      if(typeof result?.access!=='string'||typeof result?.secret!=='string')throw new Error('Invalid credentials result');
      const {access,secret}=result;
      setEdit(draft=>draft.templateId===id?{...draft,access,secret}:draft);
      setCredentials({id,status:'ready'});
    }).catch(()=>{
      if(request===credentialRequest.current)setCredentials({id,status:'error'});
    });
  }
  function backSettings(){setPage(page==='template'?'templates':page==='templates'||page==='general'?'settings':false);}
  function closeAbout(){aboutSequence.current++;setAbout(null);}
  async function openAbout(){
    const seq=++aboutSequence.current;
    setAbout({info:null,error:'',loading:true});
    try{
      const info=await invoke('about_info');
      if(!info?.name||!info?.version)throw new Error('missing package metadata');
      if(seq===aboutSequence.current)setAbout({info,error:'',loading:false});
    }catch{
      if(seq===aboutSequence.current)setAbout({info:null,error:'无法读取应用版本。',loading:false});
    }
  }
  async function aboutAction(command){
    const seq=aboutSequence.current;
    setAbout(current=>current?{...current,error:''}:current);
    try{
      await invoke(command);
    }catch{
      if(seq===aboutSequence.current)setAbout(current=>current?{...current,error:command==='open_contact_email'?'无法打开邮件应用，请在 Windows 设置中选择默认邮件应用。':'无法打开页面，请检查系统浏览器设置。'}:current);
    }
  }
  function showHistory(){
    setError('');setPage(false);setHistoryOpen(true);
  }
  function closeHistory(){
    setHistoryOpen(false);requestAnimationFrame(()=>historyButton.current?.focus({preventScroll:true}));
  }
  function refreshHistory(){setHistoryEpoch(x=>x+1);}
  function replaceHome(next){homeNow.current=next;setHome(next);}
  function validHome(result){
    if(!Array.isArray(result?.records)||typeof result.clearedThrough!=='string'||
      (result.nextCursor!==null&&typeof result.nextCursor!=='string'))throw new Error('Invalid home history');
    return result;
  }
  async function loadHome(more=false){
    if(clearInFlight.current)return;
    const previous=homeNow.current,cursor=more?previous.nextCursor:null;
    if(more&&(!cursor||homeLoading.current))return;
    const ticket=++homeRequest.current;
    homeLoading.current=true;setHomeBusy(true);
    try{
      const result=validHome(await invoke('history_home',{cursor}));
      if(ticket!==homeRequest.current||clearInFlight.current)return;
      const current=homeNow.current,same=current.clearedThrough===result.clearedThrough;
      const known=new Set(current.records.map(row=>row.id));
      const fetched=new Set(result.records.map(row=>row.id));
      if(more&&!same){refreshHistory();return;}
      let records=result.records,nextCursor=result.nextCursor;
      if(more){
        records=[...current.records,...result.records.filter(row=>!known.has(row.id))];
      }else if(same&&result.records.some(row=>known.has(row.id))){
        // Preserve older loaded pages and their exclusive cursor on refresh.
        records=[...result.records,...current.records.filter(row=>!fetched.has(row.id))];
        if(current.records.some(row=>!fetched.has(row.id)))nextCursor=current.nextCursor;
      }
      // If a burst has no overlap, the newest page cursor makes every intervening record reachable.
      const arrivals=!more&&same&&homeVisible.current&&!document.hidden?result.records.filter(row=>!known.has(row.id)).map(row=>row.id):[];
      replaceHome({records,nextCursor,clearedThrough:result.clearedThrough,arrivals,arriveAtTop:arrivals.length>0&&(homeScroll.current?.scrollTop??0)<=5});
      setHistoryIssue(false);
    }catch{
      if(ticket===homeRequest.current)setHistoryIssue(true);
    }finally{
      if(ticket===homeRequest.current){homeLoading.current=false;setHomeBusy(false);}
    }
  }
  async function clearHomepage(){
    if(clearInFlight.current||!homeNow.current.records.length)return;
    clearInFlight.current=true;++homeRequest.current;homeLoading.current=false;setClearingHome(true);setHomeBusy(false);
    try{
      const result=await invoke('history_home_clear');
      if(typeof result?.clearedThrough!=='string')throw new Error('Invalid clear result');
      replaceHome({records:[],nextCursor:null,clearedThrough:result.clearedThrough,arrivals:[],arriveAtTop:false});
      setHistoryIssue(false);flash('已清空首页');
      requestAnimationFrame(()=>historyButton.current?.focus({preventScroll:true}));
    }catch{setError('无法清空首页，请重试。');}
    finally{
      clearInFlight.current=false;setClearingHome(false);
      // A completion during the clear must be visible if committed after its watermark.
      refreshHistory();
    }
  }
  useEffect(()=>{loadHome();},[historyEpoch]);
  useEffect(()=>{if(historyOpen)historyHeading.current?.focus({preventScroll:true});},[historyOpen]);
  async function testTemplateConnection(e){
    if(connectionRunning.current||edit.templateId&&credentials?.status!=='ready')return;
    const errors=validate({...edit,credentialsSaved:false});
    const fields=connectionFields.filter(k=>errors[k]);
    if(fields.length){
      setFieldErrors(current=>({...current,...Object.fromEntries(fields.map(k=>[k,errors[k]]))}));
      const field=e.currentTarget.form?.elements.namedItem(fields[0]);field?.focus();
      return;
    }
    const revision=++connectionRevision.current;
    const {upload,access,secret,bucket}=edit;
    connectionRunning.current=true;setConnectionBusy(true);setConnection(null);
    try{
      const result=await invoke('test_template_connection',{template:{upload,access,secret,bucket}});
      if(revision===connectionRevision.current)setConnection(Object.hasOwn(connectionResult,result?.status)?result.status:'unknown');
    }catch{
      if(revision===connectionRevision.current)setConnection('unknown');
    }finally{
      connectionRunning.current=false;setConnectionBusy(false);
    }
  }
  useEffect(()=>{
    execute('bootstrap',apply);
    let loaded=true;
    async function readExplorer(){
      try{
        const notices=await invoke('take_explorer_notices');
        if(!loaded||!Array.isArray(notices))return;
        for(const notice of notices){
          if(notice.kind==='setup'){
            setHistoryOpen(false);setPage('templates');setDefaultIssue(notice.detail||'文件尚未上传，请先设置默认模板。');
            flash(notice.detail||'文件尚未上传');
          }else if(notice.kind==='notice'&&notice.detail)flash(notice.detail);
          else if(notice.kind==='error'&&notice.detail)setError(notice.detail);
        }
      }catch{}
    }
    const explorer=listen('mdl://explorer',()=>{readExplorer();});
    const historySubscription=listen('mdl://history',()=>refreshHistory());
    const subscriptions=[listen('mdl://prompt',e=>setPrompt(e.payload)),listen('mdl://drag',e=>setDrag(!!e.payload)),listen('mdl://incoming',e=>receive(e.payload)),listen('mdl://notice',e=>flash(e.payload)),listen('mdl://error',e=>setError(String(e.payload))),listen('mdl://glass',e=>setPrefs(p=>({...p,glass:!!e.payload}))),historySubscription,explorer];
    // Register before draining: a notice sent before the WebView boot is still in memory.
    explorer.then(()=>readExplorer()).catch(()=>{});
    historySubscription.then(()=>refreshHistory()).catch(()=>{});
    const historyVisible=()=>{if(!document.hidden)refreshHistory();};
    document.addEventListener('visibilitychange',historyVisible);
    let running=true;
    async function poll(){if(!running||document.hidden)return;try{
      const next=await invoke('queue_state');
      if(!running||next.revision===lastRevision.current)return;
      lastRevision.current=next.revision;
      if(next.notice&&next.notice!==lastQueueNotice.current)setError(next.notice);
      lastQueueNotice.current=next.notice??null;
      setJobs(next);
    }catch{}}
    const h=setInterval(poll,240);document.addEventListener('visibilitychange',poll);poll();return()=>{running=false;loaded=false;clearInterval(h);document.removeEventListener('visibilitychange',poll);document.removeEventListener('visibilitychange',historyVisible);subscriptions.forEach(p=>p.then(stop=>stop()).catch(()=>{}));clearTimeout(flashTimer.current);};
  },[]);
  useEffect(()=>{if(page)settingsFocus.current?.focus();},[page]);
  useEffect(()=>{
    if(!dialogKind)return;
    const previous=dialogKind==='about'?aboutButton.current:dialogKind==='connection'?connectionButton.current:document.activeElement;
    modal.current?.querySelector('button')?.focus({preventScroll:true});
    function modalKey(e){
      if(e.key==='Escape'){
        e.preventDefault();e.stopPropagation();
        if(dialogKind==='about')closeAbout();else if(dialogKind==='connection')setConnection(null);else dismissPrompt();
        return;
      }
      if(e.key!=='Tab')return;
      const buttons=Array.from(modal.current?.querySelectorAll('button:not([disabled]),input:not([disabled])')||[]);
      if(!buttons.length)return;
      const first=buttons[0],last=buttons[buttons.length-1];
      if(e.shiftKey&&document.activeElement===first){e.preventDefault();last.focus();}
      else if(!e.shiftKey&&document.activeElement===last){e.preventDefault();first.focus();}
    }
    window.addEventListener('keydown',modalKey,true);
    return()=>{window.removeEventListener('keydown',modalKey,true);previous?.focus?.({preventScroll:true});};
  },[dialogKind]);
  useEffect(()=>{document.documentElement.dataset.theme=prefs.theme;document.documentElement.dataset.glass=prefs.glass?'true':'false';},[prefs.theme,prefs.glass]);
  useEffect(()=>{
    function shortcut(e){
      if(dialogKind)return;
      if(e.ctrlKey&&e.key===','){e.preventDefault();setHistoryOpen(false);page?setPage(false):openPrefs();}
      else if(e.key==='Escape'&&!e.defaultPrevented){if(historyOpen)closeHistory();else if(page)backSettings();else if(transferOpen){e.preventDefault();setTransferOpen(false);transferButton.current?.focus({preventScroll:true});}}
    }
    window.addEventListener('keydown',shortcut);return()=>window.removeEventListener('keydown',shortcut);
  },[page,historyOpen,dialogKind,target,transferOpen]);
  useEffect(()=>{
    if(!transferOpen||page||historyOpen)return;
    function dismissOutside(event){
      if(!transferButton.current?.contains(event.target)&&!transferPanel.current?.contains(event.target))setTransferOpen(false);
    }
    document.addEventListener('pointerdown',dismissOutside,true);
    return()=>document.removeEventListener('pointerdown',dismissOutside,true);
  },[transferOpen,page,historyOpen]);
  const active=jobs.running?(jobs.jobs.find(j=>j.phase==='uploading'||j.phase==='signing')||jobs.jobs.find(j=>j.phase==='uploaded'&&!j.detail||j.phase==='queued')):null;
  const queuedCount=jobs.jobs.filter(j=>j.phase==='queued').length;
  const visibleJobs=jobs.jobs.filter(j=>j.id!==active?.id&&(j.phase!=='complete'||!j.archived));
  const settingsSized=Boolean(page||historyOpen);
  useLayoutEffect(()=>{
    const scroll=homeScroll.current,section=scroll?.parentElement;
    if(!scroll||!section)return;
    // Reserve exactly the actual classic scrollbar width, including fractional
    // DPI/zoom geometry; overlay scrollbars add no width. Keep the footer out
    // of the scrolling surface so its focus, hover and click targets stay intact.
    const measure=()=>{
      const list=scroll.querySelector('.history-list');
      if(!list||!scroll.getClientRects().length)return;
      const gutter=Math.max(0,scroll.getBoundingClientRect().right-list.getBoundingClientRect().right);
      section.style.setProperty('--home-scroll-gutter',gutter+'px');
    };
    const observer=new ResizeObserver(measure);
    observer.observe(scroll);measure();
    return()=>observer.disconnect();
  },[ready,settingsSized,home.records.length]);
  useLayoutEffect(()=>{
    if(!ready)return;
    const f=fitState.current;
    // Only one native resize in flight; send the latest integer measurement, not every observer event.
    function flush(){
      if(f.pending||!f.wanted||f.sent?.settings===f.wanted.settings&&f.sent.homeHeight===f.wanted.homeHeight&&f.sent.expanded===f.wanted.expanded&&f.sent.reduceMotion===f.wanted.reduceMotion)return;
      f.sent=f.wanted; f.pending=true;
      invoke('fit_window',f.sent).catch(()=>{}).finally(()=>{f.pending=false;flush();});
    }
    function request(settings,homeHeight){f.wanted={settings,homeHeight,expanded:settingsSized,reduceMotion:matchMedia("(prefers-reduced-motion: reduce)").matches};flush();}
    // All settings routes (including their dialogs and feedback) use the
    // native Settings preset. Contents scroll without retargeting the window.
    if(page){request(true,0);return;}
    // History stays useful even when entered from the cleared miniature.
    if(historyOpen){request(false,Math.max(400,Math.min(496,f.sent?.settings?400:window.innerHeight)));return;}
    const flow=homeFlow.current;
    const main=fitMain.current;
    if(!main||!flow)return;
    const shell=main.parentElement, header=shell.firstElementChild;
    main.scrollTop=0;
    const currentDialog=dialogKind?modal.current:null;
    let frame=0;
    const schedule=()=>{
      if(frame)return;
      frame=requestAnimationFrame(()=>{
        frame=0;
        if(!main.getClientRects().length)return;
        // Measure fixed-width Home independently of the native animation.
        // Its list cap is filled by eight compact rows; never clone the unbounded list.
        const probe=document.createElement('div');
        probe.className='window-size-probe';
        probe.style.inlineSize='calc(232px - 2px - 2 * var(--window-gutter))';
        probe.inert=true;
        probe.setAttribute('aria-hidden','true');
        const clone=flow.cloneNode(false);
        for(const child of flow.children){
          if(!child.classList.contains('home-successes')){clone.append(child.cloneNode(true));continue;}
          const section=child.cloneNode(false);
          for(const part of child.children){
            if(!part.classList.contains('home-success-scroll')){section.append(part.cloneNode(true));continue;}
            const scroll=part.cloneNode(false);
            for(const node of part.children){
              if(!node.classList.contains('history-list')){scroll.append(node.cloneNode(true));continue;}
              const list=node.cloneNode(false);
              for(const row of Array.from(node.children).slice(0,8))list.append(row.cloneNode(true));
              scroll.append(list);
            }
            section.append(scroll);
          }
          clone.append(section);
        }
        probe.append(clone);
        // Input values don't change row height; never mirror saved secrets.
        for(const input of probe.querySelectorAll('input')){
          input.removeAttribute('value');input.value='';
        }
        for(const node of probe.querySelectorAll('[id]'))node.removeAttribute('id');
        main.append(probe);
        const mainStyle=getComputedStyle(main), shellStyle=getComputedStyle(shell);
        let measured=probe.getBoundingClientRect().height+header.getBoundingClientRect().height+
          parseFloat(mainStyle.paddingTop)+parseFloat(mainStyle.paddingBottom)+
          parseFloat(shellStyle.borderTopWidth)+parseFloat(shellStyle.borderBottomWidth);
        if(currentDialog){
          // Overlays need their own natural space even if the underlying
          // Settings category is short. Native work-area clamping still wins.
          const dialog=currentDialog.cloneNode(true);
          dialog.classList.add('window-size-dialog');
          for(const node of dialog.querySelectorAll('[id]'))node.removeAttribute('id');
          probe.replaceChildren(dialog);
          measured=Math.max(measured,dialog.getBoundingClientRect().height+26);
        }
        probe.remove();
        request(false,Math.min(496,Math.ceil(measured+2)));
      });
    };
    // React updates real content; native viewport interpolation does not.
    // Observe only intrinsic content mutations, never the visible element's
    // changing width/height (which would feed the animation back into itself).
    const observer=new MutationObserver(schedule);
    observer.observe(flow,{childList:true,subtree:true,characterData:true,attributes:true,attributeFilter:['hidden','data-open']});
    if(currentDialog)observer.observe(currentDialog,{childList:true,subtree:true,characterData:true});
    schedule();
    return()=>{observer.disconnect();cancelAnimationFrame(frame);};
  },[ready,settingsSized,page,historyOpen,dialogKind]);

  function changeInput(e){
    const {name,value}=e.target;
    if(connectionFields.includes(name)){connectionRevision.current++;setConnection(null);}
    setEdit(s=>({...s,[name]:value}));
    if(fieldErrors[name])setFieldErrors(s=>({...s,[name]:undefined}));
  }
  function validate(draft){
    const errors={};
    const raw=(key)=>(draft[key]||'').trim();
    const endpoint=(value)=>{
      if(!/^https?:\/\/[^/?#@\\\s]+\/?$/i.test(value))return false;
      try{return !!new URL(value).hostname;}catch{return false;}
    };
    if(!raw('name'))errors.name='请填写模板名称。';
    if(!endpoint(raw('upload')))errors.upload='请填写 HTTP 或 HTTPS 地址，不含对象路径。';
    if(!endpoint(raw('download')))errors.download='请填写 HTTP 或 HTTPS 地址，不含对象路径。';
    if(!draft.credentialsSaved&&!raw('access'))errors.access='请填写访问密钥。';
    if((draft.access||'')&&!/^[A-Za-z0-9_.+\-]{3,128}$/.test(draft.access))errors.access='请输入有效的访问密钥，不能包含空格。';
    if(!draft.credentialsSaved&&!draft.secret)errors.secret='请填写秘密密钥。';
    if(draft.secret&&(draft.secret.length>512||/[:\u0000-\u001f\u007f-\u009f]/.test(draft.secret)))errors.secret='秘密密钥不能包含冒号或控制字符。';
    const bucket=raw('bucket');
    if(!/^[a-z0-9][a-z0-9.\-]{1,61}[a-z0-9]$/.test(bucket)||bucket.includes('..')||/^\d+(\.\d+){3}$/.test(bucket))errors.bucket='Bucket 需用小写字母、数字、点或连字符。';
    return errors;
  }
  async function save(e){
    e.preventDefault();
    if(edit.templateId&&(credentials?.id!==edit.templateId||credentials.status!=='ready'))return;
    setError('');
    const errors=validate(edit),first=Object.keys(errors)[0];
    if(first){setFieldErrors(errors);const field=e.currentTarget.elements.namedItem(first);requestAnimationFrame(()=>field?.focus());return;}
    const request=credentialRequest.current;
    if(await execute('save_template',apply,{draft:edit})&&credentialRequest.current===request){
      flash('已保存');setPage('templates');
    }
  }
  async function deleteTemplate(){
    if(deleting||!edit.templateId)return;
    const confirmDefault=edit.templateId===prefs.explorerDefaultTemplateId;
    if(!deleteConfirm){setDeleteConfirm(true);return;}
    setDeleting(true);
    try{
      if(await execute('delete_template',apply,{id:edit.templateId,confirmDefault})){
        flash('已删除');setDeleteConfirm(false);setPage('templates');
      }
    }finally{setDeleting(false);}
  }
  const replacement=edit.templateId===prefs.explorerDefaultTemplateId?prefs.templates.find(t=>t.templateId!==edit.templateId):null;
  const examples={name:'例如：现场资料',upload:'https://upload.example.com',download:'https://download.example.com',
    access:'向 MinIO 管理员获取',secret:'与 Access Key 配套的密钥',bucket:'images',prefix:'daily/'};
  const editField=(name,title,type='text',optional=false)=>{
    const message=fieldErrors[name];
    const credential=name==='secret'||name==='access';
    const reveal=credential&&Boolean(revealedKeys[name]);
    const disabled=credential&&!!edit.templateId&&credentials?.status!=='ready';
    const http=/^http:\/\//i.test(edit[name]?.trim()||'');
    const note=!message&&http&&(name==='upload'?'HTTP 上传不加密，仅在可信网络使用。':name==='download'?'HTTP 下载链接不加密，仅在可信网络使用。':null);
    return <div className="field">
      <label htmlFor={'template-'+name}>{title}</label>
      <div className="field-control">
        <div className={credential?'credential-input':undefined}>
          <input id={'template-'+name} name={name} type={credential&&!reveal?'password':type} autoComplete={credential?'new-password':'off'} spellCheck={false}
            value={edit[name]??''} onChange={changeInput} required={!optional}
            disabled={disabled} autoCapitalize={credential?'off':undefined}
            aria-invalid={message?true:undefined} aria-describedby={message?'issue-'+name:note?'note-'+name:undefined}
            placeholder={examples[name]}/>
          {credential&&<IconButton className="tool reveal-key" icon={reveal?'eyeOff':'eye'} label={'显示 '+title+' 明文'}
            title={reveal?'隐藏 '+title:'显示 '+title} aria-pressed={reveal} aria-controls={'template-'+name}
            disabled={disabled} onClick={()=>setRevealedKeys(v=>({...v,[name]:!v[name]}))}/>}
        </div>
        {note&&<small id={'note-'+name}>{note}</small>}
        {message&&<p className="field-issue" id={'issue-'+name}>{message}</p>}
      </div>
    </div>;
  };
  return <section className="shell" data-home={!settingsSized} aria-label="MinioDropLink" onDragOver={e=>e.preventDefault()} onDrop={e=>e.preventDefault()}>
   <header className="titlebar" inert={dialogKind?true:undefined} data-tauri-drag-region>
    <span className="brand" data-tauri-drag-region><img alt="" draggable="false" src={brand}/></span><strong data-tauri-drag-region>MinioDropLink</strong><span className="space" data-tauri-drag-region/>
    <div className="title-actions">
     {!settingsSized&&<div className="title-action-group home-upload-actions">
      {target&&<Choice compact icon="template" value={target.name} label={"上传模板："+target.name+" · "+target.bucket+(target.prefix?"/"+target.prefix:"")} title={"当前上传模板："+target.name+" · "+target.bucket+(target.prefix?"/"+target.prefix:"")} options={prefs.templates.map(t=>({value:t.name,label:t.name+' · '+t.bucket+(t.prefix?'/'+t.prefix:'')}))} disabled={!ready} change={value=>execute('select_template',apply,{value})}/>}
      <IconButton ref={transferButton} className={'tool transfer-trigger'+(transferOpen?' on':'')} icon="activity" label={transferOpen?'收起上传进度':'查看上传进度'}
        aria-expanded={transferOpen} aria-controls={transferPanelId} data-running={jobs.running} onClick={()=>setTransferOpen(v=>!v)}/>
     </div>}
     <div className="title-action-group home-window-actions">
      <IconButton className={'tool pin '+(prefs.alwaysOnTop?'on':'')} label="窗口置顶" title={prefs.alwaysOnTop?'取消置顶':'窗口置顶'} aria-pressed={Boolean(prefs.alwaysOnTop)} icon="pin" disabled={!ready} onClick={togglePin}/>
      <IconButton className={'tool '+(page?'on':'')} label="设置" icon="settings" aria-pressed={Boolean(page)} onClick={()=>{setHistoryOpen(false);page?setPage(false):openPrefs();}}/>
      <IconButton className="tool" label="最小化" icon="minus" onClick={()=>execute('minimize_window')}/>
      <IconButton className="tool close" label="关闭" icon="close" onClick={()=>execute('request_close')}/>
     </div>
    </div>
   </header>
   {!settingsSized&&<section ref={transferPanel} className="transfer-panel" id={transferPanelId} aria-label="上传进度"
     data-open={transferOpen} aria-hidden={!transferOpen?true:undefined} inert={!transferOpen||dialogKind?true:undefined}>
      <div className="transfer-heading"><h2>上传进度</h2><span className="transfer-queued" aria-live="polite">排队 {queuedCount}</span></div>
      {!jobs.running&&!visibleJobs.length&&<p className="transfer-empty">暂无上传</p>}
      {jobs.running&&<TransferLine job={active} onCancel={()=>execute('stop_queue')}/>}
      {!!visibleJobs.length&&<ul className="queue" aria-label="传输队列">{visibleJobs.map(j=><li key={j.id}><div><strong title={j.name}>{j.name}</strong><span>{j.detail||rails[j.phase]||j.phase}</span></div><div className="queue-actions">{j.action==='copy'&&<IconButton className="tool" icon="copy" label="复制链接" onClick={()=>execute('copy_link',()=>flash('已复制'),{id:j.id})}/>}
       {j.action==='retry'&&<IconButton className="tool" icon="retry" label="重新签名" onClick={()=>execute('retry_sign',null,{id:j.id})}/>}
       {j.dismissible&&<IconButton className="tool" icon="trash" label="移除此失败记录" aria-label={"移除失败记录："+j.name} onClick={async e=>{
         const button=e.currentTarget;
         await execute('dismiss_failed_transfer',removed=>{if(removed&&document.activeElement===button)transferButton.current?.focus({preventScroll:true});},{id:j.id});
       }}/>}</div></li>)}</ul>}
   </section>}
   <main ref={fitMain} className={page?'content settings':historyOpen?'content history':'content home-content'} inert={dialogKind?true:undefined}>
   {page&&<div className="section settings-fixed-heading">
     <IconButton className="tool" label={page==='templates'?'返回设置':'返回'} icon="back" onClick={backSettings}/>
     <h1 ref={settingsFocus} tabIndex={-1}>{page==='general'?'通用':page==='templates'?'模板管理':page==='template'?(edit.templateId?'编辑模板':'新增模板'):'设置'}</h1>
   </div>}
   {page&&<div className="settings-scroll" key={page}>{page==='settings'?<div>
     <div className="template-settings-nav">
       <button type="button" className="quiet" onClick={()=>setPage('templates')}>模板管理<span aria-hidden="true">›</span></button>
       <button type="button" className="quiet" onClick={()=>setPage('general')}>通用<span aria-hidden="true">›</span></button>
       <button type="button" className="quiet" ref={aboutButton} onClick={openAbout}>关于</button>
     </div>
   </div>:page==='general'?<div>
     <label className="field"><span>关闭界面时</span><Choice label="关闭界面时" value={prefs.closeBehavior} options={['ask','exit','background'].map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_close',apply,{value:v})}/></label>
     <label className="field"><span>外观</span><Choice label="外观" value={prefs.theme} options={['system','light','dark'].map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_theme',apply,{value:v})}/></label>
     <label className="field"><span>登录时启动</span><Choice label="登录时启动" disabled={!prefs.installed} value={!prefs.installed?'na':prefs.startup?'on':'off'} options={(prefs.installed?['off','on']:['na']).map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_startup',apply,{value:v==='on'})}/></label>
   </div>:page==='templates'?<>
     {defaultIssue&&<p className="field-issue" role="status">{defaultIssue}</p>}
     <TemplateManager templates={prefs.templates} defaultId={prefs.explorerDefaultTemplateId}
       apply={x=>{apply(x);if(x.explorerDefaultTemplateId)setDefaultIssue('');}}
       add={()=>openTemplate(null)} edit={openTemplate}/>
   </>:page==='template'?<form noValidate onSubmit={save}>
     {credentials?.status==='loading'&&<p role="status">正在读取模板密钥…</p>}
     {credentials?.status==='error'&&<p role="alert">无法读取模板密钥。请返回后重新打开。</p>}
     {editField('name','模板名称')}{editField('upload','上传地址')}{editField('download','下载链接地址')}{editField('access','Access Key','text',!!edit.credentialsSaved)}{editField('secret','Secret Key','text',!!edit.credentialsSaved)}{editField('bucket','Bucket')}    {editField('prefix','对象前缀','text',true)}
     {deleteConfirm&&<p role="status">{edit.templateId===prefs.explorerDefaultTemplateId?(replacement?'删除后，「'+replacement.name+'」将成为右键上传的默认模板。':'删除后，右键上传将没有默认模板。'):'删除这份模板？已生成的链接和历史记录不受影响。'}</p>}
     <footer className="settings-footer">
       <div className="settings-actions">
         {!deleteConfirm&&<button type="button" className="quiet" disabled={connectionBusy||!!edit.templateId&&credentials?.status!=='ready'}
           ref={connectionButton} onClick={testTemplateConnection}><Icon name="link"/>{connectionBusy?'测试中…':'测试连接'}</button>}
         {deleteConfirm&&<button type="button" disabled={deleting} onClick={()=>setDeleteConfirm(false)}>取消</button>}
         {edit.templateId&&<button type="button" disabled={deleting} onClick={deleteTemplate}>{deleteConfirm?'确认删除':'删除模板'}</button>}
       </div>
       <button className="primary" type="submit" disabled={deleting||!!edit.templateId&&credentials?.status!=='ready'}>保存模板</button>
     </footer>
   </form>:null}</div>}
   {!page&&(historyOpen?<>
     <div className="section settings-fixed-heading"><IconButton className="tool" label="返回" icon="back" onClick={closeHistory}/><h1 ref={historyHeading} tabIndex={-1}>历史记录</h1></div>
     <div className="settings-scroll"><HistoryPage Choice={Choice} IconButton={IconButton} epoch={historyEpoch} flash={flash}/></div>
   </>:<div className="home-flow" ref={homeFlow}>
    {ready&&(!target?(prefs.templates.length>0?<Choice compact value="" label="选择上传模板"
      options={[{value:'',label:'选择上传模板'},...prefs.templates.map(t=>({value:t.name,label:t.name+' · '+t.bucket}))]}
      change={value=>{if(value)execute('select_template',apply,{value});}}/>
      :<div className="empty"><button className="primary" onClick={()=>openTemplate(null)}>添加上传模板</button></div>):<>
      <div className="drop-zone">
      <button className={'drop '+(drag&&!dialogKind?'over':'')} data-file-over={Boolean(drag&&!dialogKind)} type="button" onClick={()=>{setError('');execute('pick_files',receive);}} title="拖入文件或点击选择" aria-label="拖入文件或点击选择"><span><Icon name="upload"/></span></button></div></>)}
    {ready&&(target||home.records.length>0||home.clearedThrough!==null&&home.clearedThrough!=='0'||historyIssue)&&<section className="home-successes" aria-label="首页已完成记录">
      <div ref={homeScroll} className="home-success-scroll" role="region" aria-label="首页记录列表" tabIndex={0} hidden={!home.records.length&&!historyIssue}
        onScroll={event=>{const el=event.currentTarget;if(el.scrollTop>0&&el.scrollHeight-el.scrollTop-el.clientHeight<80&&!historyIssue)loadHome(true);}}>
        <HistoryRows IconButton={IconButton} rows={home.records} flash={flash} compact arrivals={home.arrivals} arriveAtTop={home.arriveAtTop}/>
        {historyIssue&&<button type="button" className="home-load-more" disabled={homeBusy||clearingHome} onClick={()=>loadHome()}>重试加载</button>}
        {home.nextCursor!==null&&<button type="button" className="home-load-more" disabled={homeBusy||clearingHome} onClick={()=>loadHome(true)}>{homeBusy?'加载中…':'加载更多记录'}</button>}
      </div>
      <div className="home-history-controls" data-has-records={home.records.length>0}>
        <button ref={historyButton} className="home-history-open" type="button" aria-label="查看全部历史记录" title="查看全部历史记录" onClick={showHistory}>
          <svg className="recent-mark" viewBox="0 0 20 14" aria-hidden="true"><circle cx="5" cy="8" r="1.15"/><circle cx="10" cy="8" r="1.15"/><circle cx="15" cy="8" r="1.15"/></svg>
        </button>
        {home.records.length>0&&<IconButton className="tool home-clear" label="清空首页记录" title="清空首页记录（历史记录保留）" icon="trash" disabled={clearingHome} onClick={clearHomepage}/>}
      </div>
    </section>}
   </div>)}</main>
   {error?<div className="toast error-toast" inert={dialogKind?true:undefined}
     onPointerEnter={()=>setErrorPaused(true)} onPointerLeave={e=>{if(!e.currentTarget.contains(document.activeElement))setErrorPaused(false);}}
     onFocus={()=>setErrorPaused(true)} onBlur={e=>{if(!e.currentTarget.contains(e.relatedTarget)&&!e.currentTarget.matches(':hover'))setErrorPaused(false);}}>
     <span role="alert">{error}</span><IconButton className="tool" icon="close" label="关闭提示"
       onClick={()=>{setErrorPaused(false);setError('');}}/>
   </div>:notice&&(!transferOpen||notice!=='已加入队列')&&<div className="toast" role="status">{notice}</div>}
   {dialogKind==='connection'&&<div className="scrim" onClick={e=>{if(e.target===e.currentTarget)setConnection(null);}}>
     <div className="modal" ref={modal} role="dialog" aria-modal="true" aria-labelledby={connectionTitle} aria-describedby={connectionDescription}>
       <strong id={connectionTitle}>连接测试结果</strong>
       <p id={connectionDescription}>{connectionResult[connection]||connectionResult.unknown}</p>
       <div><button type="button" className="primary" onClick={()=>setConnection(null)}>确定</button></div>
     </div>
   </div>}
   {!prompt&&about&&<div className="scrim" onClick={e=>{if(e.target===e.currentTarget)closeAbout();}}>
     <div className="modal about" ref={modal} role="dialog" aria-modal="true" aria-label="关于 MinioDropLink">
       <IconButton className="tool about-close" label="关闭关于" icon="close" onClick={closeAbout}/>
       <div className="about-identity">
         <img src={brand} alt="" draggable="false"/>
         <div>{about.info&&<h2>{about.info.name}</h2>}
           <p className="about-version">{about.info?'版本 '+about.info.version:about.loading?'正在读取版本…':'版本不可用'}</p></div>
       </div>
       <p className="about-description">拖入文件上传到 MinIO，并生成可分享的下载链接。</p>
       {about.error&&<p className="about-error" role="alert">{about.error}</p>}
       <div className="about-actions">
         <button type="button" onClick={()=>aboutAction('open_contact_email')}>
           <svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round"><path d="M3.5 6h17v12h-17zM4 7l8 6 8-6"/></svg>
           联系作者
         </button>
         <button type="button" onClick={()=>aboutAction('open_project')}>
           {/* GitHub Octicons mark, MIT; see THIRD-PARTY-NOTICES.md. */}
           <svg aria-hidden="true" viewBox="0 0 16 16" fill="currentColor"><path d="M6.766 11.328c-2.063-.25-3.516-1.734-3.516-3.656 0-.781.281-1.625.75-2.188-.203-.515-.172-1.609.063-2.062.625-.078 1.468.25 1.968.703.594-.187 1.219-.281 1.985-.281.765 0 1.39.094 1.953.265.484-.437 1.344-.765 1.969-.687.218.422.25 1.515.046 2.047.5.593.766 1.39.766 2.203 0 1.922-1.453 3.375-3.547 3.64.531.344.89 1.094.89 1.954v1.625c0 .468.391.734.86.547C13.781 14.359 16 11.53 16 8.03 16 3.61 12.406 0 7.984 0 3.563 0 0 3.61 0 8.031a7.88 7.88 0 0 0 5.172 7.422c.422.156.828-.125.828-.547v-1.25c-.219.094-.5.156-.75.156-1.031 0-1.64-.562-2.078-1.609-.172-.422-.36-.672-.719-.719-.187-.015-.25-.093-.25-.187 0-.188.313-.328.625-.328.453 0 .844.281 1.25.86.313.452.64.655 1.031.655s.641-.14 1-.5c.266-.265.47-.5.657-.656"/></svg>
           项目主页
         </button>
         <button type="button" onClick={()=>aboutAction('open_updates')}><Icon name="retry"/>查看更新</button>
       </div>
     </div>
   </div>}
   {prompt&&<div className="scrim" onClick={e=>{if(e.target===e.currentTarget)dismissPrompt();}}><div className="modal" ref={modal} role="dialog" aria-modal="true" aria-label="关闭界面时">
      <strong>关闭界面时</strong>
      <p>转入后台会继续当前上传；退出会停止上传。</p>
      <div><button autoFocus onClick={()=>setPrompt('')}>取消</button><button onClick={()=>{setPrompt('');execute('resolve_close',null,{value:'exit'});}}>退出软件</button><button className="primary" onClick={()=>{setPrompt('');execute('resolve_close',null,{value:'background'});}}>转入后台</button></div>
   </div></div>}
  </section>
}
createRoot(document.getElementById('root')).render(<App/>);
