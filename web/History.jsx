import React,{useEffect,useState} from 'react';
import {invoke} from '@tauri-apps/api/core';
import './HistorySource.css';

const readableDate=(seconds)=>Number.isFinite(seconds)?new Date(seconds*1000).toLocaleString():null;
const checkLabels={available:'检查时可读',missing:'服务器未找到',unknown:'未能确认'};
const DEFAULT={records:[],templates:[],total:0,page:0,pageSize:50};

function dayBounds(day){
  if(!/^\d{4}-\d{2}-\d{2}$/.test(day))return {};
  const [year,month,date]=day.split('-').map(Number);
  const first=new Date(year,month-1,date);
  if(first.getFullYear()!==year||first.getMonth()!==month-1||first.getDate()!==date)return {};
  return {from:Math.floor(first.getTime()/1000),to:Math.floor(new Date(year,month-1,date+1).getTime()/1000)};
}

function HistorySource({id}){
  const [open,setOpen]=useState(false);
  const [source,setSource]=useState({loading:true,path:null,error:false});
  const [revealing,setRevealing]=useState(false);
  const [message,setMessage]=useState('');
  const epoch=React.useRef(0);
  useEffect(()=>{
    if(!open)return;
    let current=true;
    invoke('history_source',{id}).then(path=>{
      if(current)setSource({loading:false,path:typeof path==='string'&&path?path:null,error:false});
    }).catch(()=>{
      if(current)setSource({loading:false,path:null,error:true});
    });
    return()=>{current=false;epoch.current+=1;};
  },[id,open]);
  async function reveal(){
    if(revealing)return;
    const attempt=epoch.current;
    setRevealing(true);setMessage('');
    try{await invoke('history_reveal_source',{id});}
    catch{if(epoch.current===attempt)setMessage('无法打开源文件位置。文件可能已移动、删除，或所在磁盘不可用。');}
    finally{if(epoch.current===attempt)setRevealing(false);}
  }
  return <details className="history-source" onToggle={event=>{
    const next=event.currentTarget.open;
    if(!next){epoch.current+=1;setSource({loading:true,path:null,error:false});setRevealing(false);setMessage('');}
    setOpen(next);
  }}>
    <summary>源文件位置</summary>
    {open&&<div className="history-source-content">
      {source.loading?<div role="status">正在读取位置…</div>:source.error?<div role="status">无法读取源文件位置。</div>:source.path?<>
        <bdi className="history-source-path" dir="ltr">{source.path}</bdi>
        <button type="button" disabled={revealing} onClick={reveal}>在文件资源管理器中显示</button>
      </>:<div role="status">这条记录没有保存源文件位置。</div>}
      {message&&<div role="status">{message}</div>}
    </div>}
  </details>;
}

function HistoryRow({IconButton,item,compact,flash,refresh,onDetail,detailOpen,detailControls}){
  const [checking,setChecking]=useState(false),[inline,setInline]=useState('');
  const expired=item.expired||Number.isFinite(item.expiresAt)&&item.expiresAt<=Date.now()/1000;
  const expiry=readableDate(item.expiresAt);
  const check=item.check;
  async function copy(){
    setInline('');
    try{await invoke('history_copy',{id:item.id});flash('已复制');}
    catch(e){setInline(String(e));}
  }
  async function inspect(){
    if(checking)return;
    setInline('');setChecking(true);
    try{
      const outcome=await invoke('history_check',{id:item.id});
      setInline(outcome?.timeStatus==='expired'?'签名已过期，未发送下载请求。':
        outcome?.probe?.status==='partialContent'?'检查时可以读取。':
        outcome?.probe?.status==='okWithoutPartialContent'?'服务器返回 HTTP 200，未确认文件内容。':
        outcome?.probe?.status==='notFound'?'服务器未找到对象，或未透露它是否存在。':'未能确认是否可下载。');
      refresh();
    }catch(e){setInline(String(e));}
    finally{setChecking(false);}
  }
  const justName=!!onDetail&&!detailOpen;
  const name=<strong title={item.fileName}>{item.fileName}</strong>;
  const summary=<>
    {name}
    <span title={(item.templateName||'未命名模板')+' · '+(readableDate(item.completedAt)||'')}>{item.templateName||'未命名模板'}<span aria-hidden="true"> · </span>{readableDate(item.completedAt)}</span>
    {expiry?<span title={(expired?'已过期：':'预计最晚到期：')+expiry} className={expired?'expired':''}>{(expired?'已过期：':'预计最晚到期：')+expiry}</span>
      :<span role="note" aria-label="到期时间未知">到期时间未知</span>}
  </>;
  return <li className={justName?'history-row latest-compact':'history-row'}>
    <div className="history-details">
      {onDetail?<button type="button" className={justName?'recent-record-name is-compact':'recent-record-name'} title={item.fileName}
        aria-label={'最新记录详情：'+item.fileName} aria-expanded={detailOpen} aria-controls={detailControls} onClick={onDetail}>
        {justName?name:summary}<span className="recent-ellipsis" aria-hidden="true">...</span>
      </button>:summary}
      {!compact&&check&&<span>{checkLabels[check.status]||checkLabels.unknown} · {readableDate(check.checkedAt)}</span>}
      {!compact&&<HistorySource id={item.id}/>}
      {!justName&&inline&&<span className="history-feedback" role="status">{inline}</span>}
    </div>
    {!justName&&<div className="history-tools">
      {!compact&&<IconButton className="tool" icon="verify" label="验证这条链接" disabled={checking} onClick={inspect}/>}
      <IconButton className="tool" icon="copy" label={expired?'签名已过期':'复制这条链接'} disabled={expired} onClick={copy}/>
    </div>}
  </li>;
}

export function HistoryRows({IconButton,rows,flash,onRefresh,compact=false,onDetail,detailOpen,detailControls}){
  if(!rows.length)return null;
  return <ul className={'history-list'+(compact?' recent':'')} aria-label={compact?'最近完成':'已生成链接记录'}>
    {rows.map(item=><HistoryRow key={item.id} IconButton={IconButton} item={item} compact={compact} flash={flash} refresh={onRefresh} onDetail={onDetail} detailOpen={detailOpen} detailControls={detailControls}/>)}
  </ul>;
}

export function HistoryPage({Choice,IconButton,epoch,onRefresh,flash}){
  const [day,setDay]=useState(''),[filter,setFilter]=useState(''),[page,setPage]=useState(0);
  const [result,setResult]=useState(DEFAULT),[loadError,setLoadError]=useState(''),[busy,setBusy]=useState(true);
  const [,updateClock]=useState(0);
  useEffect(()=>{
    const timer=setInterval(()=>updateClock(n=>n+1),60000);
    return()=>clearInterval(timer);
  },[]);
  useEffect(()=>{
    let fresh=true;setBusy(true);setLoadError('');
    invoke('history_list',{query:{...dayBounds(day),templateName:filter||null,page}}).then(data=>{
      if(fresh)setResult(data);
    }).catch(e=>{if(fresh)setLoadError(String(e));})
      .finally(()=>{if(fresh)setBusy(false);});
    return()=>{fresh=false;};
  },[day,filter,page,epoch]);
  const filters=[{label:'所有模板',value:''},...(result.templates||[]).map(entry=>({label:entry,value:entry}))];
  if(filter&&!filters.some(entry=>entry.value===filter))filters.push({label:filter,value:filter});
  const pages=Math.max(1,Math.ceil(result.total/result.pageSize));
  return <div className="history-page">
    <div className="history-filters">
      <label>日期<input type="date" value={day} onChange={e=>{setDay(e.target.value);setPage(0);}}/></label>
      <div className="history-template"><span>模板</span><Choice label="筛选历史模板" value={filter} options={filters} change={v=>{setFilter(v);setPage(0);}}/></div>
    </div>
    {loadError?<p role="alert" className="error">{loadError}</p>:!busy&&!result.records.length?(
      <p className="history-empty">{day||filter?'没有符合筛选的记录。':'还没有生成的链接。'}</p>
    ):null}
    <HistoryRows IconButton={IconButton} rows={result.records} flash={flash} onRefresh={onRefresh}/>
    {pages>1&&<nav className="history-pagination" aria-label="历史分页">
      <button type="button" disabled={busy||page===0} onClick={()=>setPage(n=>n-1)}>上一页</button>
      <span>{page+1} / {pages}</span>
      <button type="button" disabled={busy||page+1>=pages} onClick={()=>setPage(n=>n+1)}>下一页</button>
    </nav>}
  </div>;
}

