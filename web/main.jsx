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
const drawn={template:"M3 7h7l2 2h9v10H3zM3 7V5h7l2 2h7",pin:'M16 3l5 5-2 2-2-1-4 4 1 3-2 2-3-3-5 5m5-5-3-3 2-2 3 1 4-4-1-2z',upload:'M12 16V4m-5 5 5-5 5 5M5 14v5h14v-5',settings:'M12 3v2m0 14v2M3 12h2m14 0h2M5.6 5.6 7 7m10 10 1.4 1.4m0-12.8L17 7M7 17l-1.4 1.4M16 12a4 4 0 1 1-8 0 4 4 0 1 1 8 0Z',minus:'M5 12h14',close:'m6 6 12 12m0-12L6 18',down:'m6 9 6 6 6-6',back:'m13 6-6 6 6 6m-5-6h11',copy:'M8 8h11v12H8zM5 16V4h10',retry:'M19 10a7 7 0 1 0-2 8m-2-8h4V6',check:'m5 12 4 4L19 6',stop:'M7 7h10v10H7z',link:'M11 6h7v7m0-7-8 8m7 1v4H5V7h4',info:'M12 11v5m0-8h.01M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0Z',history:'M21 12a9 9 0 1 1-2.7-6.4M21 4v5h-5m-4-2v5l3 2',verify:'M12 3l7 3v5c0 4-3 7-7 9-4-2-7-5-7-9V6zm-3 8 2 2 4-4'};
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
      const clip=trigger.closest('.settings-scroll,.content')?.getBoundingClientRect();
      if(clip&&(r.bottom<=clip.top||r.top>=clip.bottom)){close(true);return;}
      const below=Math.max(0,window.innerHeight-margin-r.bottom-gap);
      const above=Math.max(0,r.top-margin-gap);
      const items=body.firstElementChild;
      if(!items)return;
      const wanted=Math.min(248,items.offsetHeight+2);
      const side=below>=wanted||below>=above?'down':'up';
      const height=Math.max(1,Math.floor(side==='down'?below:above));
      const width=Math.max(1,Math.min(icon?Math.max(r.width,205):r.width,window.innerWidth-margin*2));
      const left=Math.max(margin,Math.min(r.left,window.innerWidth-margin-width));
      const bottom=window.innerHeight-r.top+gap;
      const layout={width,left,'--drawer-height':Math.min(wanted,height)+'px',
        ...(side==='down'?{top:r.bottom+gap}:{bottom})};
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
      <div ref={list} id={id} className="popup" role="listbox" aria-label={label} tabIndex={-1}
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

const timeResult={unexpired:'签名尚未到期，不代表文件仍可访问。',expired:'签名已过期。',notYetValid:'签名时间尚未到，请检查系统时间。',unsigned:'未发现预签名有效期。'};
const probeResult={notRequested:'',skippedOutsideTimeWindow:'签名不在有效时间内，未发送请求。',unsupportedSignedHeaders:'链接还需特定请求头，未发送请求。',partialContent:'服务器确认了所请求的首字节范围。',okWithoutPartialContent:'服务器返回 HTTP 200，未确认文件内容。',accessDenied:'服务器当前拒绝访问，不能据此判断是否过期。',notFound:'服务器未找到对象，或未透露对象是否存在。',rangeNotSatisfiable:'服务器未接受范围读取，暂不能确认。',redirectNotFollowed:'服务器要求跳转，未跟随。',rateLimited:'服务器限制了检查频率。',serverError:'下载服务器当前异常。',otherHttp:'暂不能确认是否可下载。',unavailable:'暂不能连接下载地址。'};
function LinkResult({data}){
  const expiration=data.expiresAtUnix?new Date(data.expiresAtUnix*1000).toLocaleString():null;
  return <><p>{timeResult[data.timeStatus]||'未能读出签名有效期。'}{expiration&&<> 到期：{expiration}</>}</p>
    {data.probe?.status&&data.probe.status!=='notRequested'&&<p>{probeResult[data.probe.status]||'暂不能确认是否可下载。'} {data.probe.httpStatus?('HTTP '+data.probe.httpStatus):''}</p>}</>;
}
function BucketResult({data}){
  const rule=data.lifecycle, policy=data.anonymous;
  const anon=!policy?'无法确认匿名权限。':policy.reportedPermission==='none'?'服务端未报告匿名授权。':
    '已读取匿名策略摘要；实际访问仍取决于对象和策略条件。';
  const lifecycle=!rule?'无法确认对象生命周期规则。':rule.enabledExpirationRules>0?
    '检测到 '+rule.enabledExpirationRules+' 条启用的过期规则；不代表该对象一定命中。':
    '未看到启用的最新对象过期规则。';
  return <><p>{anon}</p><p>{lifecycle}</p></>;
}

function App(){
  const [prefs,setPrefs]=useState(initial),[jobs,setJobs]=useState({running:false,jobs:[],revision:0});
  const [page,setPageRaw]=useState(false),[edit,setEdit]=useState(empty),[fieldErrors,setFieldErrors]=useState({});
  const [error,setError]=useState(''),[notice,setNotice]=useState(''),[prompt,setPrompt]=useState('');
  const [drag,setDrag]=useState(false),[ready,setReady]=useState(false),[about,setAbout]=useState(null);
  const [defaultIssue,setDefaultIssue]=useState(''),[deleteConfirm,setDeleteConfirm]=useState(false),[deleting,setDeleting]=useState(false);
  const pinChanging=useRef(false);
  const flashTimer=useRef(),lastRevision=useRef(-1),settingsFocus=useRef(null),modal=useRef(null);
  const aboutButton=useRef(null),aboutSequence=useRef(0),linkButton=useRef(null),linkSequence=useRef(0);
  const [linkCheck,setLinkCheck]=useState(null);
  const homeFlow=useRef(null),fitState=useRef({wanted:null,sent:null,pending:false});
  const [recentExpanded,setRecentExpanded]=useState(false),recentDrawerId=useId();
  const [recent,setRecent]=useState([]),[historyIssue,setHistoryIssue]=useState(false),[historyOpen,setHistoryOpen]=useState(false),[historyEpoch,setHistoryEpoch]=useState(0);
  const historyButton=useRef(null),historyHeading=useRef(null);
  const credentialRequest=useRef(0);
  const [credentials,setCredentials]=useState(null);
  function setPage(next){
    if(next!=='template'){
      credentialRequest.current++;
      setCredentials(null);
      setEdit(empty);
      setFieldErrors({});
    }
    setPageRaw(next);
  }
  const dialogKind=prompt||(linkCheck?'link':about?'about':'');
  const target=prefs.templates.find(t=>t.name===prefs.selectedTemplate);
  const editingStored=prefs.templates.find(t=>t.templateId===edit.templateId);
  const linkCheckReady=!!editingStored&&['upload','download','bucket','prefix'].every(k=>edit[k]===editingStored[k])&&credentials?.id===edit.templateId&&credentials.status==='ready'&&edit.access===credentials.access&&edit.secret===credentials.secret;
  function apply(x){setPrefs(x);setReady(true);}
  function flash(n){clearTimeout(flashTimer.current);setNotice(n);flashTimer.current=setTimeout(()=>setNotice(''),1250);}
  async function execute(name,p,args={}){try{const r=await invoke(name,args);if(p)p(r);return true;}catch(e){setError(String(e));return false;}}
  async function togglePin(){
    if(!ready||pinChanging.current)return;
    pinChanging.current=true;
    try{await execute('set_always_on_top',alwaysOnTop=>setPrefs(current=>({...current,alwaysOnTop})),{value:!prefs.alwaysOnTop});}
    finally{pinChanging.current=false;}
  }
  function receive(result){if(result==='setup')setPage('templates');}
  function dismissPrompt(){setPrompt('');}
  function openPrefs(){setError('');setPage('settings');}
  function openTemplate(t){
    const request=++credentialRequest.current;
    const id=t?.templateId;
    setDeleteConfirm(false);setFieldErrors({});setError('');
    setEdit({...empty,...t,access:'',secret:''});
    setCredentials(id?{id,status:'loading'}:null);
    setPage('template');
    if(!id)return;
    invoke('template_credentials',{id}).then(result=>{
      if(request!==credentialRequest.current)return;
      if(typeof result?.access!=='string'||typeof result?.secret!=='string')throw new Error('Invalid credentials result');
      const {access,secret}=result;
      setEdit(draft=>draft.templateId===id?{...draft,access,secret}:draft);
      setCredentials({id,status:'ready',access,secret});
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
    const copying=command==='copy_contact_email';
    try{
      await invoke(command);
      if(copying&&seq===aboutSequence.current){
        setAbout(current=>current?{...current,contactCopied:true,error:''}:current);
        window.setTimeout(()=>{if(seq===aboutSequence.current)setAbout(current=>current?{...current,contactCopied:false}:current);},1200);
      }
    }catch{
      if(seq===aboutSequence.current)setAbout(current=>current?{...current,error:copying?'无法复制邮箱。也可以选中邮箱手动复制。':'无法打开页面，请检查系统浏览器设置。'}:current);
    }
  }
  function showHistory(){
    setError('');setPage(false);setHistoryOpen(true);
  }
  function closeHistory(){
    setHistoryOpen(false);requestAnimationFrame(()=>historyButton.current?.focus({preventScroll:true}));
  }
  function refreshHistory(){setHistoryEpoch(x=>x+1);}
  useEffect(()=>{
    let fresh=true;
    invoke('history_recent').then(rows=>{if(fresh&&Array.isArray(rows)){setRecent(rows);setHistoryIssue(false);}}).catch(()=>{if(fresh)setHistoryIssue(true);});
    return()=>{fresh=false;};
  },[historyEpoch]);
  useEffect(()=>{if(historyOpen)historyHeading.current?.focus({preventScroll:true});},[historyOpen]);
  function openLinkCheck(){
    if(!linkCheckReady)return;
    linkSequence.current++;
    setLinkCheck({template:editingStored.name,templateId:editingStored.templateId,text:'',busy:'',result:null,rules:null,error:''});
  }
  function closeLinkCheck(){linkSequence.current++;setLinkCheck(null);}
  function editLink(text){
    linkSequence.current++;
    setLinkCheck(current=>current?{...current,text,busy:'',result:null,error:''}:current);
  }
  async function testLink(mode){
    if(!linkCheck||linkCheck.busy||mode!=='rules'&&!linkCheck.text.trim())return;
    const seq=++linkSequence.current;
    const templateId=linkCheck.templateId;
    setLinkCheck(current=>current?{...current,busy:mode,error:''}:current);
    try{
      const outcome=mode==='rules'
        ? await invoke('read_bucket_limits',{templateId})
        : await invoke('check_link',{templateId,link:linkCheck.text.trim(),probe:mode==='probe'});
      if(seq===linkSequence.current)setLinkCheck(current=>current?{
        ...current,busy:'',...(mode==='rules'?{rules:outcome}:{result:outcome})
      }:current);
    }catch(e){
      if(seq===linkSequence.current)setLinkCheck(current=>current?{...current,busy:'',error:String(e)}:current);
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
    const subscriptions=[listen('mdl://prompt',e=>setPrompt(e.payload)),listen('mdl://drag',e=>setDrag(!!e.payload)),listen('mdl://incoming',e=>receive(e.payload)),listen('mdl://notice',e=>flash(e.payload)),listen('mdl://error',e=>setError(String(e.payload))),listen('mdl://glass',e=>setPrefs(p=>({...p,glass:!!e.payload}))),listen('mdl://history',()=>refreshHistory()),explorer];
    // Register before draining: a notice sent before the WebView boot is still in memory.
    explorer.then(()=>readExplorer()).catch(()=>{});
    let running=true;
    async function poll(){if(!running||document.hidden)return;try{const next=await invoke('queue_state');if(!running||next.revision===lastRevision.current)return;lastRevision.current=next.revision;setJobs(next);}catch{}}
    const h=setInterval(poll,240);document.addEventListener('visibilitychange',poll);poll();return()=>{running=false;loaded=false;clearInterval(h);document.removeEventListener('visibilitychange',poll);subscriptions.forEach(p=>p.then(stop=>stop()).catch(()=>{}));clearTimeout(flashTimer.current);};
  },[]);
  useEffect(()=>{if(page)settingsFocus.current?.focus();},[page]);
  useEffect(()=>{
    if(!dialogKind)return;
    const previous=dialogKind==='about'?aboutButton.current:dialogKind==='link'?linkButton.current:document.activeElement;
    modal.current?.querySelector(dialogKind==='link'?'input':'button')?.focus({preventScroll:true});
    function modalKey(e){
      if(e.key==='Escape'){
        e.preventDefault();e.stopPropagation();
        if(dialogKind==='about')closeAbout();else if(dialogKind==='link')closeLinkCheck();else dismissPrompt();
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
      else if(e.key==='Escape'&&!e.defaultPrevented){if(historyOpen)closeHistory();else if(page)backSettings();}
    }
    window.addEventListener('keydown',shortcut);return()=>window.removeEventListener('keydown',shortcut);
  },[page,historyOpen,dialogKind,target]);
  const visibleJobs=jobs.jobs.filter(j=>j.phase!=='complete'||!j.archived);
  const settingsSized=Boolean(page||historyOpen);
  const drawerOpen=recentExpanded&&recent.length>0;
  useLayoutEffect(()=>{
    if(!ready)return;
    const f=fitState.current;
    // Only one native resize in flight; send the latest integer measurement, not every observer event.
    function flush(){
      if(f.pending||!f.wanted||f.sent?.settings===f.wanted.settings&&f.sent.homeHeight===f.wanted.homeHeight&&f.sent.expanded===f.wanted.expanded&&f.sent.reduceMotion===f.wanted.reduceMotion)return;
      f.sent=f.wanted; f.pending=true;
      invoke('fit_window',f.sent).catch(()=>{}).finally(()=>{f.pending=false;flush();});
    }
    function request(settings,homeHeight){f.wanted={settings,homeHeight,expanded:settings||drawerOpen,reduceMotion:matchMedia("(prefers-reduced-motion: reduce)").matches};flush();}
    if(settingsSized){request(true,165);return;}
    const flow=homeFlow.current;
    if(!flow)return;
    const main=flow.parentElement, shell=main.parentElement, header=main.previousElementSibling;
    main.scrollTop=0;
    let frame=0;
    const schedule=()=>{
      if(frame)return;
      frame=requestAnimationFrame(()=>{
        frame=0;
        const bottom=flow.getBoundingClientRect().bottom;
        const start=shell.getBoundingClientRect().top;
        if(!flow.getClientRects().length)return;
        // Fit to the drawer's final layout, not each intermediate animated height.
        // A scrolled Home likewise retains the same intrinsic target.
        const drawerCorrection=[...flow.querySelectorAll('[data-home-motion]')].reduce((delta,item)=>{
          const final=item.dataset.open==='true'?item.querySelector('[data-home-natural]').getBoundingClientRect().height:0;
          return delta+final-item.getBoundingClientRect().height;
        },0);
        const measured=bottom-start+drawerCorrection+main.scrollTop+parseFloat(getComputedStyle(main).paddingBottom)+parseFloat(getComputedStyle(shell).borderBottomWidth);
        request(false,Math.ceil(measured+5));
      });
    };
    const observer=new ResizeObserver(schedule);
    observer.observe(flow);
    if(header)observer.observe(header);
    schedule();
    return()=>{observer.disconnect();cancelAnimationFrame(frame);};
  },[ready,settingsSized,drawerOpen]);
  useEffect(()=>{if(!recent.length)setRecentExpanded(false);},[recent.length]);

  function changeInput(e){
    const {name,value}=e.target;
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
    const http=/^http:\/\//i.test(edit[name]?.trim()||'');
    const note=!message&&http&&(name==='upload'?'HTTP 上传不加密，仅在可信网络使用。':name==='download'?'HTTP 下载链接不加密，仅在可信网络使用。':null);
    return <div className="field">
      <label htmlFor={'template-'+name}>{title}</label>
      <div className="field-control">
        <input id={'template-'+name} name={name} type={type} autoComplete="off" spellCheck={false}
          value={edit[name]??''} onChange={changeInput} required={!optional}
          disabled={credential&&!!edit.templateId&&credentials?.status!=='ready'} autoCapitalize={credential?'off':undefined}
          aria-invalid={message?true:undefined} aria-describedby={message?'issue-'+name:note?'note-'+name:undefined}
          placeholder={examples[name]}/>
        {note&&<small id={'note-'+name}>{note}</small>}
        {message&&<p className="field-issue" id={'issue-'+name}>{message}</p>}
      </div>
    </div>;
  };
  const active=jobs.jobs.find(j=>j.phase==='uploading'||j.phase==='signing');
  return <section className="shell" aria-label="MinioDropLink" onDragOver={e=>e.preventDefault()} onDrop={e=>e.preventDefault()}>
   <header className="titlebar" inert={dialogKind?true:undefined} data-tauri-drag-region>
    <span className="brand" data-tauri-drag-region><img alt="" draggable="false" src={brand}/></span><strong data-tauri-drag-region>MinioDropLink</strong><span className="space" data-tauri-drag-region/>
    {!page&&!historyOpen&&target&&<Choice compact icon="template" value={target.name} label={"上传模板："+target.name+" · "+target.bucket+(target.prefix?"/"+target.prefix:"")} title={"当前上传模板："+target.name+" · "+target.bucket+(target.prefix?"/"+target.prefix:"")} options={prefs.templates.map(t=>({value:t.name,label:t.name+' · '+t.bucket+(t.prefix?'/'+t.prefix:'')}))} disabled={!ready||jobs.running} change={value=>execute('select_template',apply,{value})}/>}
    <IconButton className={'tool pin '+(prefs.alwaysOnTop?'on':'')} label="窗口置顶" title={prefs.alwaysOnTop?'取消置顶':'窗口置顶'} aria-pressed={Boolean(prefs.alwaysOnTop)} icon="pin" disabled={!ready} onClick={togglePin}/>
    <IconButton className={'tool '+(page?'on':'')} label="设置" icon="settings" onClick={()=>{setHistoryOpen(false);page?setPage(false):openPrefs();}}/><IconButton className="tool" label="最小化" icon="minus" onClick={()=>execute('minimize_window')}/><IconButton className="tool close" label="关闭" icon="close" onClick={()=>execute('request_close')}/>
   </header>
   <main className={page?'content settings':historyOpen?'content history':drawerOpen?'content recent-wide':'content'} inert={dialogKind?true:undefined}>
   {page&&<div className="section settings-fixed-heading">
     <IconButton className="tool" label={page==='templates'?'返回设置':'返回'} icon="back" onClick={backSettings}/>
     <h1 ref={settingsFocus} tabIndex={-1}>{page==='general'?'通用':page==='templates'?'模板管理':page==='template'?(edit.templateId?'编辑模板':'新增模板'):'设置'}</h1>
   </div>}
   {page&&<div className="settings-scroll" key={page}>{page==='settings'?<div>
     <div className="template-settings-nav">
       <button type="button" className="quiet" onClick={()=>setPage('templates')}>模板管理<span aria-hidden="true">›</span></button>
       <button type="button" className="quiet" onClick={()=>setPage('general')}>通用<span aria-hidden="true">›</span></button>
     </div>
       <div className="settings-actions">
         <button type="button" className="quiet" ref={aboutButton} onClick={openAbout}><Icon name="info"/>关于</button>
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
       {edit.templateId&&<div className="settings-actions">
         {!deleteConfirm&&<button type="button" className="quiet" ref={linkButton} disabled={!linkCheckReady}
           title={linkCheckReady?'检查链接':'保存模板后可以检查链接'} onClick={openLinkCheck}><Icon name="link"/>检查链接</button>}
         {deleteConfirm&&<button type="button" disabled={deleting} onClick={()=>setDeleteConfirm(false)}>取消</button>}
         <button type="button" disabled={deleting} onClick={deleteTemplate}>{deleteConfirm?'确认删除':'删除模板'}</button>
       </div>}
       <button className="primary" type="submit" disabled={deleting||!!edit.templateId&&credentials?.status!=='ready'}>保存模板</button>
     </footer>
   </form>:null}</div>}
   {!page&&(historyOpen?<>
     <div className="section settings-fixed-heading"><IconButton className="tool" label="返回" icon="back" onClick={closeHistory}/><h1 ref={historyHeading} tabIndex={-1}>历史记录</h1></div>
     <div className="settings-scroll"><HistoryPage Choice={Choice} IconButton={IconButton} epoch={historyEpoch} onRefresh={refreshHistory} flash={flash}/></div>
   </>:<div className="home-flow" ref={homeFlow}>
    {ready&&(!target?(prefs.templates.length>0?<Choice compact value="" label="选择上传模板"
      options={[{value:'',label:'选择上传模板'},...prefs.templates.map(t=>({value:t.name,label:t.name+' · '+t.bucket}))]}
      change={value=>{if(value)execute('select_template',apply,{value});}}/>
      :<div className="empty"><button className="primary" onClick={()=>openTemplate(null)}>添加上传模板</button></div>):<>
      <div className="drop-zone">
      <button className={'drop '+(drag?'over':'')} type="button" onClick={()=>{setError('');execute('pick_files',receive);}} title="拖入文件或点击选择" aria-label="拖入文件或点击选择"><span><Icon name="upload"/></span></button></div></>)}
    {!!recent.length&&<section className="recent-drawer" aria-label="最近记录">
      <HistoryRows IconButton={IconButton} rows={recent.slice(0,1)} flash={flash} onRefresh={refreshHistory} compact discloseSummary summaryOpen={drawerOpen}/>
      <div className="recent-motion recent-drawer-content" id={recentDrawerId} data-home-motion="true" data-open={drawerOpen}
        inert={!drawerOpen?true:undefined} aria-hidden={!drawerOpen?true:undefined}>
        <div className="recent-motion-clip"><div data-home-natural="true">
          <HistoryRows IconButton={IconButton} rows={recent.slice(1,5)} flash={flash} onRefresh={refreshHistory} compact/>
        </div></div>
      </div>
      <div className="recent-controls" data-open={drawerOpen}>
        <button className="recent-toggle" type="button" aria-label={drawerOpen?'收起最近记录':'展开最近记录'} title={drawerOpen?'收起最近记录':'展开最近记录'} aria-expanded={drawerOpen} aria-controls={recentDrawerId} onClick={()=>setRecentExpanded(v=>!v)}>
          <svg className="recent-mark" viewBox="0 0 20 14" aria-hidden="true">
            <g className="recent-mark-dots"><circle cx="5" cy="8" r="1.15"/><circle cx="10" cy="8" r="1.15"/><circle cx="15" cy="8" r="1.15"/></g>
            <path className="recent-mark-up" d="M10 4 14 10H6Z"/>
          </svg>
        </button>
        <div className="recent-history-slot" inert={!drawerOpen?true:undefined} aria-hidden={!drawerOpen?true:undefined}>
          <IconButton ref={historyButton} className="tool recent-history-action" label="查看全部历史记录" icon="history" onClick={showHistory}/>
        </div>
      </div>
    </section>}
    {!!visibleJobs.length&&<ul className="queue" aria-label="传输队列">{visibleJobs.map(j=><li key={j.id}><div><strong title={j.name}>{j.name}</strong><span>{j.detail||rails[j.phase]||j.phase}</span></div>{j.action==='copy'&&<IconButton className="tool" icon="copy" label="复制链接" onClick={()=>execute('copy_link',()=>flash('已复制'),{id:j.id})}/>}
       {j.action==='retry'&&<IconButton className="tool" icon="retry" label="重新签名" onClick={()=>execute('retry_sign',null,{id:j.id})}/>}</li>)}</ul>}
    {jobs.running&&<div className="meter"><div><span>{active?.phase==='signing'?'正在生成链接':(active?.progress?.counters||'正在上传')+(active?.progress?.speed?' · '+active.progress.speed:'')+(active?.progress?.eta?' · '+active.progress.eta:'')}</span><progress max="100" value={active?.progress?.percent??undefined}/></div><IconButton className="tool" icon="stop" label="取消当前批次" onClick={()=>execute('stop_queue')}/></div>}
    {error&&<p className="error" role="alert">{error}</p>}
   </div>)}{settingsSized&&error&&<p className="error" role="alert">{error}</p>}</main>
   {notice&&<div className="toast" role="status">{notice}</div>}
   {!prompt&&about&&<div className="scrim" onClick={e=>{if(e.target===e.currentTarget)closeAbout();}}>
     <div className="modal about" ref={modal} role="dialog" aria-modal="true" aria-label="关于 MinioDropLink">
       <IconButton className="tool about-close" label="关闭关于" icon="close" onClick={closeAbout}/>
       <div className="about-identity">
         <img src={brand} alt="" draggable="false"/>
         <div>{about.info&&<h2>{about.info.name}</h2>}
           <p className="about-version">{about.info?'版本 '+about.info.version:about.loading?'正在读取版本…':'版本不可用'}</p></div>
       </div>
       <p className="about-description">拖入文件上传到 MinIO，并生成可分享的下载链接。</p>
       {about.info?.contactEmail&&<section className="about-contact">
         <span>联系邮箱</span>
         <div className="about-address">
           <strong>{about.info.contactEmail}</strong>
           <IconButton className="tool" label="复制邮箱" title={about.contactCopied?'已复制':'复制邮箱'} icon={about.contactCopied?'check':'copy'} onClick={()=>aboutAction('copy_contact_email')}/>
         </div>
       </section>}
       {about.error&&<p className="about-error" role="alert">{about.error}</p>}
       <div className="about-actions">
         <button type="button" className="quiet" onClick={()=>aboutAction('open_project')}><Icon name="link"/>项目主页</button>
         <button type="button" onClick={()=>aboutAction('open_updates')}><Icon name="link"/>查看更新</button>
       </div>
     </div>
   </div>}
   {!prompt&&linkCheck&&<div className="scrim" onClick={e=>{if(e.target===e.currentTarget)closeLinkCheck();}}>
     <section className="modal link-check" ref={modal} role="dialog" aria-modal="true" aria-label="检查链接">
       <IconButton className="tool about-close" label="关闭检查" icon="close" onClick={closeLinkCheck}/>
       <h2>检查链接</h2>
       <p>当前模板：{linkCheck.template}</p>
       <label htmlFor="link-to-check">已有下载链接</label>
       <input id="link-to-check" type="text" inputMode="url" autoComplete="off" spellCheck={false}
         value={linkCheck.text} maxLength={8192} placeholder="粘贴当前模板的下载链接" onChange={e=>editLink(e.target.value)}/>
       {linkCheck.error&&<p className="about-error" role="alert">{linkCheck.error}</p>}
       <div className="check-feedback" role="status">
         {linkCheck.busy&&<p>正在检查…</p>}
         {linkCheck.result&&<LinkResult data={linkCheck.result}/>}
         {linkCheck.rules&&<BucketResult data={linkCheck.rules}/>}
       </div>
       <div className="about-actions">
         <button type="button" className="quiet" disabled={!!linkCheck.busy} onClick={()=>testLink('rules')}>查看桶规则</button>
         <button type="button" disabled={!linkCheck.text.trim()||!!linkCheck.busy} onClick={()=>testLink('time')}>读取有效期</button>
         <button type="button" className="primary" disabled={!linkCheck.text.trim()||!!linkCheck.busy} onClick={()=>testLink('probe')}>验证下载</button>
       </div>
     </section>
   </div>}
   {prompt&&<div className="scrim" onClick={e=>{if(e.target===e.currentTarget)dismissPrompt();}}><div className="modal" ref={modal} role="dialog" aria-modal="true" aria-label="关闭界面时">
      <strong>关闭界面时</strong>
      <p>转入后台会继续当前上传；退出会停止上传。</p>
      <div><button autoFocus onClick={()=>setPrompt('')}>取消</button><button onClick={()=>{setPrompt('');execute('resolve_close',null,{value:'exit'});}}>退出软件</button><button className="primary" onClick={()=>{setPrompt('');execute('resolve_close',null,{value:'background'});}}>转入后台</button></div>
   </div></div>}
  </section>
}
createRoot(document.getElementById('root')).render(<App/>);
