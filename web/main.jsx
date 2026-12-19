import React,{useEffect,useLayoutEffect,useRef,useState} from 'react';
import {createRoot} from 'react-dom/client';
import {createPortal} from 'react-dom';
import {invoke} from '@tauri-apps/api/core';
import {listen} from '@tauri-apps/api/event';
import './style.css';

const strings={system:'跟随系统',light:'浅色',dark:'暗色',ask:'询问',exit:'退出软件',background:'转入后台',off:'关闭',on:'开启',na:'仅安装版支持'};
const initial={selectedTemplate:null,templates:[],closeBehavior:'ask',theme:'system',installed:false,startup:false,glass:false};
const empty={name:'',upload:'',download:'',access:'',secret:'',bucket:'',prefix:''};
const rails={queued:'等待上传',uploading:'正在上传',uploaded:'已上传',signing:'正在生成链接',complete:'已生成链接',uncertain:'上传结果未确认',sourceChanged:'源文件已更改',skipped:'未上传',failed:'上传失败'};
const drawn={upload:'M12 16V4m-5 5 5-5 5 5M5 14v5h14v-5',settings:'M12 3v2m0 14v2M3 12h2m14 0h2M5.6 5.6 7 7m10 10 1.4 1.4m0-12.8L17 7M7 17l-1.4 1.4M16 12a4 4 0 1 1-8 0 4 4 0 1 1 8 0Z',minus:'M5 12h14',close:'m6 6 12 12m0-12L6 18',down:'m6 9 6 6 6-6',back:'m13 6-6 6 6 6m-5-6h11',copy:'M8 8h11v12H8zM5 16V4h10',retry:'M19 10a7 7 0 1 0-2 8m-2-8h4V6',check:'m5 12 4 4L19 6',stop:'M7 7h10v10H7z',link:'M11 6h7v7m0-7-8 8m7 1v4H5V7h4'};
const Icon=({name})=><svg aria-hidden="true" width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round"><path d={drawn[name]}/></svg>;
const IconButton=({label,icon,onClick,...props})=><button {...props} type="button" title={label} aria-label={label} onClick={onClick}><Icon name={icon}/></button>;

function Choice({value,options,label,change,compact=false,disabled=false}){
  const [open,setOpen]=useState(false),[active,setActive]=useState(0),[pos,setPos]=useState({});
  const button=useRef(),list=useRef();
  const selected=Math.max(0,options.findIndex(o=>o.value===value));
  function dismiss(focus=false){setOpen(false);if(focus)button.current?.focus();}
  function commit(i){const o=options[i];if(o&&!o.disabled){change(o.value);dismiss(true);}}
  function key(e,i){
    if(['ArrowDown','ArrowUp','Home','End','Enter',' ','Escape'].includes(e.key)){e.preventDefault();e.stopPropagation();}
    else if(e.key==='Tab'){dismiss();return;}else{return;}
    if(e.key==='Escape'){dismiss(true);return;}
    if(e.key==='Enter'||e.key===' '){if(open)commit(i);else{setActive(selected);setOpen(true);}return;}
    if(!open){setActive(selected);setOpen(true);return;}
    let n=e.key==='Home'?0:e.key==='End'?options.length-1:(i+(e.key==='ArrowDown'?1:-1)+options.length)%options.length;
    setActive(n);
  }
  useLayoutEffect(()=>{
    if(!open||!button.current||!list.current)return;
    function place(){
      const r=button.current?.getBoundingClientRect(), b=list.current;if(!r||!b)return;
      const border=Math.max(0,b.offsetHeight-b.clientHeight);
      const height=Math.min(b.scrollHeight+border,240,window.innerHeight-18);
      let y=r.bottom+6;
      if(y+height>window.innerHeight-8 && r.top-height-6>8)y=r.top-height-6;
      const bounded=Math.max(8,Math.min(y,window.innerHeight-height-8));
      setPos({width:Math.min(r.width,window.innerWidth-16),left:Math.max(8,Math.min(r.left,window.innerWidth-r.width-8)),top:bounded,maxHeight:height});
    }
    const outside=e=>{if(!list.current?.contains(e.target)&&!button.current?.contains(e.target))dismiss();};
    place();window.addEventListener('resize',place);window.addEventListener('scroll',place,true);
    document.addEventListener('pointerdown',outside);return()=>{window.removeEventListener('resize',place);window.removeEventListener('scroll',place,true);document.removeEventListener('pointerdown',outside);};
  },[open]);
  useEffect(()=>{if(!open)return;const row=list.current?.children[active];row?.focus({preventScroll:true});row?.scrollIntoView({block:'nearest',inline:'nearest'});},[open,active]);
  return <><button type="button" ref={button} aria-label={label} aria-expanded={open} aria-haspopup="listbox" className={compact?'route choice':'choice'} onKeyDown={e=>key(e,selected)} disabled={disabled} onClick={()=>{setActive(selected);setOpen(!open);}}><span>{options.find(o=>o.value===value)?.label||label}</span><Icon name="down"/></button>
  {open&&createPortal(<div className="popup" role="listbox" aria-label={label} style={pos} ref={list}>{options.map((o,i)=><button key={o.value} type="button" role="option" aria-selected={o.value===value} tabIndex={-1} className={o.value===value?'selected':''} onKeyDown={e=>key(e,i)} onClick={()=>commit(i)}><span>{o.label}</span>{o.value===value&&<Icon name="check"/>}</button>)}</div>,document.body)}</>;
}

function App(){
  const [prefs,setPrefs]=useState(initial),[jobs,setJobs]=useState({running:false,jobs:[],revision:0}),[page,setPage]=useState(false),[edit,setEdit]=useState(empty),[error,setError]=useState(''),[notice,setNotice]=useState(''),[prompt,setPrompt]=useState(''),[drag,setDrag]=useState(false),[ready,setReady]=useState(false);
  const flashTimer=useRef(),lastRevision=useRef(-1),settingsFocus=useRef(null),modal=useRef(null);
  const target=prefs.templates.find(t=>t.name===prefs.selectedTemplate);
  function apply(x){setPrefs(x);setReady(true);}
  function flash(n){clearTimeout(flashTimer.current);setNotice(n);flashTimer.current=setTimeout(()=>setNotice(''),1250);}
  async function execute(name,p,args={}){try{const r=await invoke(name,args);if(p)p(r);return true;}catch(e){setError(String(e));return false;}}
  function receive(result){if(result==='confirm_http')setPrompt('http');if(result==='setup')setPage(true);}
  function dismissPrompt(){if(prompt==='http')execute('resolve_http',null,{allow:false});setPrompt('');}
  function form(t){const m=t||empty;setEdit({...empty,...m,secret:''});}
  function openPrefs(t=target){form(t);setError('');setPage(true);}
  useEffect(()=>{
    execute('bootstrap',apply);
    const subscriptions=[listen('mdl://prompt',e=>setPrompt(e.payload)),listen('mdl://drag',e=>setDrag(!!e.payload)),listen('mdl://incoming',e=>receive(e.payload)),listen('mdl://notice',e=>flash(e.payload)),listen('mdl://error',e=>setError(String(e.payload))),listen('mdl://glass',e=>setPrefs(p=>({...p,glass:!!e.payload})))];
    let running=true;
    async function poll(){if(!running||document.hidden)return;try{const next=await invoke('queue_state');if(!running||next.revision===lastRevision.current)return;lastRevision.current=next.revision;setJobs(next);}catch{}}
    const h=setInterval(poll,240);document.addEventListener('visibilitychange',poll);poll();return()=>{running=false;clearInterval(h);document.removeEventListener('visibilitychange',poll);subscriptions.forEach(p=>p.then(stop=>stop()).catch(()=>{}));clearTimeout(flashTimer.current);};
  },[]);
  useEffect(()=>{if(page)settingsFocus.current?.focus();},[page]);
  useEffect(()=>{
    if(!prompt)return;
    const previous=document.activeElement;
    modal.current?.querySelector('button')?.focus();
    function modalKey(e){
      if(e.key==='Escape'){e.preventDefault();e.stopPropagation();dismissPrompt();return;}
      if(e.key!=='Tab')return;
      const buttons=Array.from(modal.current?.querySelectorAll('button')||[]);
      if(!buttons.length)return;
      const first=buttons[0],last=buttons[buttons.length-1];
      if(e.shiftKey&&document.activeElement===first){e.preventDefault();last.focus();}
      else if(!e.shiftKey&&document.activeElement===last){e.preventDefault();first.focus();}
    }
    window.addEventListener('keydown',modalKey,true);
    return()=>{window.removeEventListener('keydown',modalKey,true);previous?.focus?.();};
  },[prompt]);
  useEffect(()=>{document.documentElement.dataset.theme=prefs.theme;document.documentElement.dataset.glass=prefs.glass?'true':'false';},[prefs.theme,prefs.glass]);
  useEffect(()=>{
    function shortcut(e){if(e.ctrlKey&&e.key===','){e.preventDefault();page?setPage(false):openPrefs();}else if(e.key==='Escape'&&page&&!prompt&&!e.defaultPrevented){setPage(false);}}
    window.addEventListener('keydown',shortcut);return()=>window.removeEventListener('keydown',shortcut);
  },[page,prompt,target]);
  useEffect(()=>{if(!ready)return;invoke('fit_window',{settings:page,rows:jobs.jobs.length,uploading:jobs.running,configured:!!target,problem:!!error}).catch(()=>{});},[ready,page,jobs.jobs.length,jobs.running,!!target,!!error]);
  function changeInput(e){setEdit(s=>({...s,[e.target.name]:e.target.value}));}
  async function save(e){e.preventDefault();setError('');if(await execute('save_template',x=>{apply(x);form(x.templates.find(t=>t.name===x.selectedTemplate));},{draft:edit})){flash('已保存');setPage(false);}}
  const editField=(name,title,type='text',optional=false)=><label className="field"><span>{title}</span><input name={name} type={type} autoComplete="off" spellCheck={false} value={edit[name]} onChange={changeInput} required={!optional} placeholder={(name==='secret'||name==='access')&&edit.credentialsSaved?'留空保留已有密钥':undefined}/></label>;
  const active=jobs.jobs.find(j=>j.phase==='uploading'||j.phase==='signing');
  return <section className="shell" aria-label="MinioDropLink" onDragOver={e=>e.preventDefault()} onDrop={e=>e.preventDefault()}>
   <header className="titlebar" data-tauri-drag-region><span className="brand" data-tauri-drag-region><Icon name="upload"/></span><strong data-tauri-drag-region>MinioDropLink</strong><span className="space" data-tauri-drag-region/>
    <IconButton className={'tool '+(page?'on':'')} label="设置" icon="settings" onClick={()=>page?setPage(false):openPrefs()}/><IconButton className="tool" label="最小化" icon="minus" onClick={()=>execute('minimize_window')}/><IconButton className="tool close" label="关闭" icon="close" onClick={()=>execute('request_close')}/>
   </header>
   <main className={page?'content settings':'content'}>{page?<form onSubmit={save}>
     <div className="section"><IconButton className="tool" label="返回" icon="back" onClick={()=>setPage(false)}/><h1 ref={settingsFocus} tabIndex={-1}>设置</h1></div>
     {prefs.templates.length>0&&<label className="field"><span>已有模板</span><Choice label="选择已保存模板" value={edit.name} options={[...prefs.templates.map(t=>({label:t.name,value:t.name})),{label:'新增模板',value:'__new'}]} change={v=>form(prefs.templates.find(t=>t.name===v))}/></label>}
     {editField('name','模板名称')}{editField('upload','上传地址')}{editField('download','下载链接地址')}{editField('access','Access Key','text',!!edit.credentialsSaved)}{editField('secret','Secret Key','password',!!edit.credentialsSaved)}{editField('bucket','Bucket')}{editField('prefix','对象前缀','text',true)}
     <label className="field"><span>点击 × 时</span><Choice label="关闭行为" value={prefs.closeBehavior} options={['ask','exit','background'].map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_close',apply,{value:v})}/></label>
     <label className="field"><span>外观</span><Choice label="外观" value={prefs.theme} options={['system','light','dark'].map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_theme',apply,{value:v})}/></label>
     <label className="field"><span>登录时启动</span><Choice label="登录时启动" disabled={!prefs.installed} value={!prefs.installed?'na':prefs.startup?'on':'off'} options={(prefs.installed?['off','on']:['na']).map(v=>({value:v,label:strings[v]}))} change={v=>execute('set_startup',apply,{value:v==='on'})}/></label>
     <footer className="settings-footer"><button type="button" className="update" onClick={()=>execute('open_updates')}><Icon name="link"/>查看更新</button><button className="primary" type="submit">保存模板</button></footer>
   </form>:<>
    {ready&&(!target?<div className="empty"><button className="primary" onClick={()=>openPrefs()}>添加上传模板</button></div>:<>
      <Choice compact value={target.name} label="上传模板" options={prefs.templates.map(t=>({value:t.name,label:t.name+' · '+t.bucket+(t.prefix?'/'+t.prefix:'')}))} disabled={jobs.running} change={value=>execute('select_template',apply,{value})}/>
      <button className={'drop '+(drag?'over':'')} type="button" onClick={()=>{setError('');execute('pick_files',receive);}} title="拖入文件或点击选择" aria-label="拖入文件或点击选择"><span><Icon name="upload"/></span></button></>)}
    {!!jobs.jobs.length&&<ul className="queue" aria-label="传输队列">{jobs.jobs.map(j=><li key={j.id}><div><strong title={j.name}>{j.name}</strong><span>{j.detail||rails[j.phase]||j.phase}</span></div>{j.action==='copy'&&<IconButton className="tool" icon="copy" label="复制链接" onClick={()=>execute('copy_link',()=>flash('已复制'),{id:j.id})}/>}
       {j.action==='retry'&&<IconButton className="tool" icon="retry" label="重新签名" onClick={()=>execute('retry_sign',null,{id:j.id})}/>}</li>)}</ul>}
    {jobs.running&&<div className="meter"><div><span>{active?.phase==='signing'?'正在生成链接':(active?.progress?.counters||'正在上传')+(active?.progress?.speed?' · '+active.progress.speed:'')+(active?.progress?.eta?' · '+active.progress.eta:'')}</span><progress max="100" value={active?.progress?.percent??undefined}/></div><IconButton className="tool" icon="stop" label="取消当前批次" onClick={()=>execute('stop_queue')}/></div>}
   </>}{error&&<p className="error" role="alert">{error}</p>}</main>
   {notice&&<div className="toast" role="status">{notice}</div>}
   {prompt&&<div className="scrim" onClick={e=>{if(e.target===e.currentTarget)dismissPrompt();}}><div className="modal" ref={modal} role="dialog" aria-modal="true" aria-label={prompt==='http'?'确认 HTTP 上传':'点击关闭时'}>
      <strong>{prompt==='http'?'这个上传地址使用 HTTP':'关闭窗口时怎么处理？'}</strong>
      <p>{prompt==='http'?'只有在可信且获准的网络中才应继续。':'转入后台会继续当前上传；退出会停止上传。'}</p>
      <div>{prompt==='http'?<><button autoFocus onClick={dismissPrompt}>取消</button><button className="primary" onClick={()=>{setPrompt('');execute('resolve_http',null,{allow:true});}}>继续上传</button></>:<><button autoFocus onClick={()=>setPrompt('')}>取消</button><button onClick={()=>{setPrompt('');execute('resolve_close',null,{value:'exit'});}}>退出软件</button><button className="primary" onClick={()=>{setPrompt('');execute('resolve_close',null,{value:'background'});}}>转入后台</button></>}</div>
   </div></div>}
  </section>
}
createRoot(document.getElementById('root')).render(<App/>);
