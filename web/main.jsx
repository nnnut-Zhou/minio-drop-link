import React,{useEffect,useLayoutEffect,useId,useRef,useState} from 'react';
import {createRoot} from 'react-dom/client';
import {createPortal} from 'react-dom';
import {invoke} from '@tauri-apps/api/core';
import {listen} from '@tauri-apps/api/event';
import brand from './brand.svg';
import './style.css';

const strings={system:'跟随系统',light:'浅色',dark:'暗色',ask:'询问',exit:'退出软件',background:'转入后台',off:'关闭',on:'开启',na:'仅安装版支持'};
const initial={selectedTemplate:null,templates:[],closeBehavior:'ask',theme:'system',installed:false,startup:false,glass:false};
const empty={name:'',upload:'',download:'',access:'',secret:'',bucket:'',prefix:''};
const rails={queued:'等待上传',uploading:'正在上传',uploaded:'已上传',signing:'正在生成链接',complete:'已生成链接',uncertain:'上传结果未确认',sourceChanged:'源文件已更改',skipped:'未上传',failed:'上传失败'};
const drawn={upload:'M12 16V4m-5 5 5-5 5 5M5 14v5h14v-5',settings:'M12 3v2m0 14v2M3 12h2m14 0h2M5.6 5.6 7 7m10 10 1.4 1.4m0-12.8L17 7M7 17l-1.4 1.4M16 12a4 4 0 1 1-8 0 4 4 0 1 1 8 0Z',minus:'M5 12h14',close:'m6 6 12 12m0-12L6 18',down:'m6 9 6 6 6-6',back:'m13 6-6 6 6 6m-5-6h11',copy:'M8 8h11v12H8zM5 16V4h10',retry:'M19 10a7 7 0 1 0-2 8m-2-8h4V6',check:'m5 12 4 4L19 6',stop:'M7 7h10v10H7z',link:'M11 6h7v7m0-7-8 8m7 1v4H5V7h4',info:'M12 11v5m0-8h.01M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0Z'};
const Icon=({name})=><svg aria-hidden="true" width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round"><path d={drawn[name]}/></svg>;
const IconButton=({label,icon,onClick,...props})=><button {...props} type="button" title={label} aria-label={label} onClick={onClick}><Icon name={icon}/></button>;

function Choice({value,options,label,change,compact=false,disabled=false}){
  const [phase,setPhase]=useState('closed'),[active,setActive]=useState(-1),[pos,setPos]=useState(null);
  const phaseNow=useRef('closed'),button=useRef(null),list=useRef(null),scroll=useRef(null),id=useId();
  const selected=options.findIndex(o=>o.value===value);
  const open=phase==='open';
  const first=options.findIndex(o=>!o.disabled);
  const last=options.findLastIndex(o=>!o.disabled);
  const optionId=i=>id+'-opt-'+i;
  function close(restore=false){
    if(phaseNow.current!=='open')return;
    const next=window.matchMedia('(prefers-reduced-motion: reduce)').matches?'closed':'closing';
    phaseNow.current=next;
    if(restore&&!disabled)button.current?.focus({preventScroll:true});
    else if(document.activeElement===list.current)list.current?.blur();
    setPhase(next);
  }
  function show(preferred=selected){
    if(disabled||first<0)return;
    setActive(preferred>=0&&!options[preferred]?.disabled?preferred:first);
    setPos(null);phaseNow.current='open';setPhase('open');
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
      const clip=trigger.closest('.content')?.getBoundingClientRect();
      if(clip&&(r.bottom<=clip.top||r.top>=clip.bottom)){close(true);return;}
      const below=Math.max(0,window.innerHeight-margin-r.bottom-gap);
      const above=Math.max(0,r.top-margin-gap);
      const wanted=Math.min(248,body.scrollHeight+2);
      const side=below>=wanted||below>=above?'down':'up';
      const height=Math.max(1,Math.floor(side==='down'?below:above));
      const width=Math.max(1,Math.min(r.width,window.innerWidth-margin*2));
      const left=Math.max(margin,Math.min(r.left,window.innerWidth-margin-width));
      const bottom=window.innerHeight-r.top+gap;
      setPos({side,layout:{width,left,maxHeight:Math.min(wanted,height),
        ...(side==='down'?{top:r.bottom+gap}:{bottom})}});
    }
    function schedule(){cancelAnimationFrame(frame);frame=requestAnimationFrame(place);}
    function outside(e){if(!list.current?.contains(e.target)&&!button.current?.contains(e.target))close();}
    const observer=new ResizeObserver(schedule);
    if(button.current)observer.observe(button.current);
    if(scroll.current)observer.observe(scroll.current);
    place();
    window.addEventListener('resize',schedule);
    window.addEventListener('scroll',schedule,true);
    document.addEventListener('pointerdown',outside);
    return()=>{cancelAnimationFrame(frame);observer.disconnect();window.removeEventListener('resize',schedule);
      window.removeEventListener('scroll',schedule,true);document.removeEventListener('pointerdown',outside);};
  },[open,options.length]);
  const positioned=!!pos;
  useLayoutEffect(()=>{
    if(open&&positioned)list.current?.focus({preventScroll:true});
  },[open,positioned]);
  useLayoutEffect(()=>{
    if(!open||!scroll.current||active<0)return;
    const body=scroll.current,row=body.children[active];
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
      aria-controls={open?id:undefined} className={compact?'route choice':'choice'} onKeyDown={e=>key(e,true)}
      disabled={disabled} onClick={()=>phaseNow.current==='open'?close(true):show()}>
      <span>{options[selected]?.label||label}</span><Icon name="down"/>
    </button>
    {phase!=='closed'&&createPortal(
      <div ref={list} id={id} className="popup" role="listbox" aria-label={label} tabIndex={-1}
        aria-activedescendant={open&&active>=0?optionId(active):undefined}
        aria-hidden={open?undefined:true} inert={open?undefined:true}
        data-state={phase} data-side={pos?.side||'down'} data-positioned={positioned}
        style={pos?.layout} onKeyDown={e=>key(e)}
        onAnimationEnd={e=>{
          if(e.target===e.currentTarget&&e.animationName==='choice-dismiss'&&phaseNow.current==='closing'){
            phaseNow.current='closed';setPhase('closed');
          }
        }}>
        <div className="popup-scroll" ref={scroll}>
          {options.map((o,i)=><div key={o.value} id={optionId(i)} role="option" aria-selected={o.value===value}
            aria-disabled={o.disabled||undefined} data-active={i===active} className="popup-option"
            onClick={()=>commit(i)}>
            <span>{o.label}</span>{o.value===value&&<Icon name="check"/>}
          </div>)}
        </div>
      </div>,document.body)}
  </>;
}

function App(){
  const [prefs,setPrefs]=useState(initial),[jobs,setJobs]=useState({running:false,jobs:[],revision:0});
  const [page,setPage]=useState(false),[edit,setEdit]=useState(empty),[fieldErrors,setFieldErrors]=useState({});
  const [error,setError]=useState(''),[notice,setNotice]=useState(''),[prompt,setPrompt]=useState('');
  const [drag,setDrag]=useState(false),[ready,setReady]=useState(false),[about,setAbout]=useState(null);
  const flashTimer=useRef(),lastRevision=useRef(-1),settingsFocus=useRef(null),modal=useRef(null);
  const aboutButton=useRef(null),aboutSequence=useRef(0);
  const dialogKind=prompt||(about?'about':'');
  const target=prefs.templates.find(t=>t.name===prefs.selectedTemplate);
  function apply(x){setPrefs(x);setReady(true);}
  function flash(n){clearTimeout(flashTimer.current);setNotice(n);flashTimer.current=setTimeout(()=>setNotice(''),1250);}
  async function execute(name,p,args={}){try{const r=await invoke(name,args);if(p)p(r);return true;}catch(e){setError(String(e));return false;}}
  function receive(result){if(result==='confirm_http')setPrompt('http');if(result==='setup')setPage(true);}
  function dismissPrompt(){if(prompt==='http')execute('resolve_http',null,{allow:false});setPrompt('');}
  function form(t){const m=t||empty;setEdit({...empty,...m,secret:''});setFieldErrors({});}
  function openPrefs(t=target){form(t);setError('');setPage(true);}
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
    try{await invoke(command);}
    catch{if(seq===aboutSequence.current)setAbout(current=>current?{...current,error:'无法打开页面，请检查系统浏览器设置。'}:current);}
  }
  useEffect(()=>{
    execute('bootstrap',apply);
    const subscriptions=[listen('mdl://prompt',e=>setPrompt(e.payload)),listen('mdl://drag',e=>setDrag(!!e.payload)),listen('mdl://incoming',e=>receive(e.payload)),listen('mdl://notice',e=>flash(e.payload)),listen('mdl://error',e=>setError(String(e.payload))),listen('mdl://glass',e=>setPrefs(p=>({...p,glass:!!e.payload})))];
    let running=true;
    async function poll(){if(!running||document.hidden)return;try{const next=await invoke('queue_state');if(!running||next.revision===lastRevision.current)return;lastRevision.current=next.revision;setJobs(next);}catch{}}
    const h=setInterval(poll,240);document.addEventListener('visibilitychange',poll);poll();return()=>{running=false;clearInterval(h);document.removeEventListener('visibilitychange',poll);subscriptions.forEach(p=>p.then(stop=>stop()).catch(()=>{}));clearTimeout(flashTimer.current);};
  },[]);
  useEffect(()=>{if(page)settingsFocus.current?.focus();},[page]);
  useEffect(()=>{
    if(!dialogKind)return;
    const previous=dialogKind==='about'?aboutButton.current:document.activeElement;
    modal.current?.querySelector('button')?.focus({preventScroll:true});
    function modalKey(e){
      if(e.key==='Escape'){
        e.preventDefault();e.stopPropagation();
        if(dialogKind==='about')closeAbout();else dismissPrompt();
        return;
      }
      if(e.key!=='Tab')return;
      const buttons=Array.from(modal.current?.querySelectorAll('button:not([disabled])')||[]);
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
      if(e.ctrlKey&&e.key===','){e.preventDefault();page?setPage(false):openPrefs();}
      else if(e.key==='Escape'&&page&&!e.defaultPrevented){setPage(false);}
    }
    window.addEventListener('keydown',shortcut);return()=>window.removeEventListener('keydown',shortcut);
  },[page,dialogKind,target]);
  useEffect(()=>{if(!ready)return;invoke('fit_window',{settings:page,rows:jobs.jobs.length,uploading:jobs.running,configured:!!target,problem:!!error}).catch(()=>{});},[ready,page,jobs.jobs.length,jobs.running,!!target,!!error]);
  function changeInput(e){
    const {name,value}=e.target;
    setEdit(s=>({...s,[name]:value}));
    if(fieldErrors[name])setFieldErrors(s=>({...s,[name]:undefined}));
  }
  function validate(draft){
    const errors={};
    const raw=(key)=>(draft[key]||'').trim();
    const endpoint=(value,secure)=>{
      if(!(secure?/^https:\/\/[^/?#@\\\s]+\/?$/i:/^https?:\/\/[^/?#@\\\s]+\/?$/i).test(value))return false;
      try{return !!new URL(value).hostname;}catch{return false;}
    };
    if(!raw('name'))errors.name='请填写模板名称。';
    if(!endpoint(raw('upload'),false))errors.upload='请填写 HTTP 或 HTTPS 地址，不含对象路径。';
    if(!endpoint(raw('download'),true))errors.download='请填写 HTTPS 地址，不含对象路径。';
    if(!draft.credentialsSaved&&!raw('access'))errors.access='请填写访问密钥。';
    if((draft.access||'')&&!/^[A-Za-z0-9_.+\-]{3,128}$/.test(draft.access))errors.access='请输入有效的访问密钥，不能包含空格。';
    if(!draft.credentialsSaved&&!draft.secret)errors.secret='请填写秘密密钥。';
    if(draft.secret&&(draft.secret.length>512||/[:\u0000-\u001f\u007f-\u009f]/.test(draft.secret)))errors.secret='秘密密钥不能包含冒号或控制字符。';
    const bucket=raw('bucket');
    if(!/^[a-z0-9][a-z0-9.\-]{1,61}[a-z0-9]$/.test(bucket)||bucket.includes('..')||/^\d+(\.\d+){3}$/.test(bucket))errors.bucket='Bucket 需用小写字母、数字、点或连字符。';
    return errors;
  }
  async function save(e){
    e.preventDefault();setError('');
    const errors=validate(edit),first=Object.keys(errors)[0];
    if(first){setFieldErrors(errors);const field=e.currentTarget.elements.namedItem(first);requestAnimationFrame(()=>field?.focus());return;}
    if(await execute('save_template',x=>{apply(x);form(x.templates.find(t=>t.name===x.selectedTemplate));},{draft:edit})){
      flash('已保存');setPage(false);
    }
  }
  const examples={name:'例如：现场资料',upload:'https://upload.example.com',download:'https://download.example.com',
    access:'向 MinIO 管理员获取',secret:'与 Access Key 配套的密钥',bucket:'images',prefix:'daily/'};
  const editField=(name,title,type='text',optional=false)=>{
    const message=fieldErrors[name];
    const credential=name==='secret'||name==='access';
    return <div className="field">
      <label htmlFor={'template-'+name}>{title}</label>
      <div className="field-control">
        <input id={'template-'+name} name={name} type={type} autoComplete="off" spellCheck={false}
          value={edit[name]??''} onChange={changeInput} required={!optional}
          aria-invalid={message?true:undefined} aria-describedby={message?'issue-'+name:undefined}
          placeholder={credential&&edit.credentialsSaved?'留空保留已有密钥':examples[name]}/>
        {message&&<p className="field-issue" id={'issue-'+name}>{message}</p>}
      </div>
    </div>;
  };
  const active=jobs.jobs.find(j=>j.phase==='uploading'||j.phase==='signing');
  return <section className="shell" aria-label="MinioDropLink" onDragOver={e=>e.preventDefault()} onDrop={e=>e.preventDefault()}>
   <header className="titlebar" inert={dialogKind?true:undefined} data-tauri-drag-region>
    <span className="brand" data-tauri-drag-region><img alt="" draggable="false" src={brand}/></span><strong data-tauri-drag-region>MinioDropLink</strong><span className="space" data-tauri-drag-region/>
    <IconButton className={'tool '+(page?'on':'')} label="设置" icon="settings" onClick={()=>page?setPage(false):openPrefs()}/><IconButton className="tool" label="最小化" icon="minus" onClick={()=>execute('minimize_window')}/><IconButton className="tool close" label="关闭" icon="close" onClick={()=>execute('request_close')}/>
   </header>
   <main className={page?'content settings':'content'} inert={dialogKind?true:undefined}>{page?<form noValidate onSubmit={save}>
     <div className="section"><IconButton className="tool" label="返回" icon="back" onClick={()=>setPage(false)}/><h1 ref={settingsFocus} tabIndex={-1}>设置</h1></div>
     {prefs.templates.length>0&&<label className="field"><span>已有模板</span><Choice label="选择已保存模板" value={edit.name} options={[...prefs.templates.map(t=>({label:t.name,value:t.name})),{label:'新增模板',value:'__new'}]} change={v=>form(prefs.templates.find(t=>t.name===v))}/></label>}
     {editField('name','模板名称')}{editField('upload','上传地址')}{editField('download','下载链接地址')}{editField('access','Access Key','text',!!edit.credentialsSaved)}{editField('secret','Secret Key','password',!!edit.credentialsSaved)}{editField('bucket','Bucket')}{editField('prefix','对象前缀','text',true)}
     <label className="field"><span>点击 × 时</span><Choice label="关闭行为" value={prefs.closeBehavior} options={['ask','exit','background'].map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_close',apply,{value:v})}/></label>
     <label className="field"><span>外观</span><Choice label="外观" value={prefs.theme} options={['system','light','dark'].map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_theme',apply,{value:v})}/></label>
     <label className="field"><span>登录时启动</span><Choice label="登录时启动" disabled={!prefs.installed} value={!prefs.installed?'na':prefs.startup?'on':'off'} options={(prefs.installed?['off','on']:['na']).map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_startup',apply,{value:v==='on'})}/></label>
     <footer className="settings-footer">
       <button type="button" className="quiet" ref={aboutButton} onClick={openAbout}><Icon name="info"/>关于</button>
       <button className="primary" type="submit">保存模板</button>
     </footer>
   </form>:<>
    {ready&&(!target?<div className="empty"><button className="primary" onClick={()=>openPrefs()}>添加上传模板</button></div>:<>
      <Choice compact value={target.name} label="上传模板" options={prefs.templates.map(t=>({value:t.name,label:t.name+' · '+t.bucket+(t.prefix?'/'+t.prefix:'')}))} disabled={jobs.running} change={value=>execute('select_template',apply,{value})}/>
      <button className={'drop '+(drag?'over':'')} type="button" onClick={()=>{setError('');execute('pick_files',receive);}} title="拖入文件或点击选择" aria-label="拖入文件或点击选择"><span><Icon name="upload"/></span></button></>)}
    {!!jobs.jobs.length&&<ul className="queue" aria-label="传输队列">{jobs.jobs.map(j=><li key={j.id}><div><strong title={j.name}>{j.name}</strong><span>{j.detail||rails[j.phase]||j.phase}</span></div>{j.action==='copy'&&<IconButton className="tool" icon="copy" label="复制链接" onClick={()=>execute('copy_link',()=>flash('已复制'),{id:j.id})}/>}
       {j.action==='retry'&&<IconButton className="tool" icon="retry" label="重新签名" onClick={()=>execute('retry_sign',null,{id:j.id})}/>}</li>)}</ul>}
    {jobs.running&&<div className="meter"><div><span>{active?.phase==='signing'?'正在生成链接':(active?.progress?.counters||'正在上传')+(active?.progress?.speed?' · '+active.progress.speed:'')+(active?.progress?.eta?' · '+active.progress.eta:'')}</span><progress max="100" value={active?.progress?.percent??undefined}/></div><IconButton className="tool" icon="stop" label="取消当前批次" onClick={()=>execute('stop_queue')}/></div>}
   </>}{error&&<p className="error" role="alert">{error}</p>}</main>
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
       {about.error&&<p className="about-error" role="alert">{about.error}</p>}
       <div className="about-actions">
         <button type="button" className="quiet" onClick={()=>aboutAction('open_project')}><Icon name="link"/>项目主页</button>
         <button type="button" onClick={()=>aboutAction('open_updates')}><Icon name="link"/>查看更新</button>
       </div>
     </div>
   </div>}
   {prompt&&<div className="scrim" onClick={e=>{if(e.target===e.currentTarget)dismissPrompt();}}><div className="modal" ref={modal} role="dialog" aria-modal="true" aria-label={prompt==='http'?'确认 HTTP 上传':'点击关闭时'}>
      <strong>{prompt==='http'?'这个上传地址使用 HTTP':'关闭窗口时怎么处理？'}</strong>
      <p>{prompt==='http'?'只有在可信且获准的网络中才应继续。':'转入后台会继续当前上传；退出会停止上传。'}</p>
      <div>{prompt==='http'?<><button autoFocus onClick={dismissPrompt}>取消</button><button className="primary" onClick={()=>{setPrompt('');execute('resolve_http',null,{allow:true});}}>继续上传</button></>:<><button autoFocus onClick={()=>setPrompt('')}>取消</button><button onClick={()=>{setPrompt('');execute('resolve_close',null,{value:'exit'});}}>退出软件</button><button className="primary" onClick={()=>{setPrompt('');execute('resolve_close',null,{value:'background'});}}>转入后台</button></>}</div>
   </div></div>}
  </section>
}
createRoot(document.getElementById('root')).render(<App/>);
