import React,{useRef,useState} from 'react';
import {invoke} from '@tauri-apps/api/core';
import './TemplateManager.css';

export function TemplateManager({templates,defaultId,apply,add,edit}){
  const drag=useRef(null), pending=useRef(false);
  const [busy,setBusy]=useState(false),[over,setOver]=useState(null),[message,setMessage]=useState('');
  const ids=templates.map(t=>t.templateId);
  async function save(next,confirmDefault){
    if(pending.current)return;
    pending.current=true;setBusy(true);setMessage('');
    try{await apply(await invoke('reorder_templates',{orderedIds:next,confirmDefault}));}
    catch{setMessage('未能保存模板顺序，请重试。');}
    finally{pending.current=false;setBusy(false);}
  }
  function move(id,target){
    const from=ids.indexOf(id);
    if(from<0||target<0||target>=ids.length||from===target)return;
    const next=[...ids];
    next.splice(from,1);next.splice(target,0,id);
    save(next,!!defaultId||target===0);
  }
  return <div className="template-manager">
    {templates.length>0&&!defaultId&&<p>尚未设置默认模板。置顶其他模板，或将第一项设为默认。</p>}
    <ul className="template-manager-list" aria-label="模板顺序">
      {templates.map((t,i)=>{
        const id=t.templateId;
        return <li key={id} className={over===id?'drop-target':''}
          onDragOver={e=>{if(!drag.current||busy)return;e.preventDefault();e.dataTransfer.dropEffect='move';setOver(id);}}
          onDrop={e=>{if(!drag.current||busy)return;e.preventDefault();e.stopPropagation();move(drag.current,i);drag.current=null;setOver(null);}}>
          <span className="template-handle" aria-hidden="true" draggable={!busy}
            onDragStart={e=>{drag.current=id;e.dataTransfer.effectAllowed='move';e.dataTransfer.setData('application/x-miniodroplink-template','1');}}
            onDragEnd={()=>{drag.current=null;setOver(null);}}>⠿</span>
          <button type="button" className="template-name" disabled={busy} onClick={()=>edit(t)}>{t.name}</button>
          {i===0&&id===defaultId&&<span className="template-default">默认</span>}
          {i===0&&!defaultId&&<button type="button" disabled={busy} onClick={()=>save(ids,true)}>设为默认</button>}
          {i>0&&<button type="button" disabled={busy} aria-label={'将 '+t.name+' 置顶并设为默认'} title="置顶并设为默认" onClick={()=>move(id,0)}>⇈</button>}
          <button type="button" disabled={busy||i===0} aria-label={'上移 '+t.name} onClick={()=>move(id,i-1)}>↑</button>
          <button type="button" disabled={busy||i===ids.length-1} aria-label={'下移 '+t.name} onClick={()=>move(id,i+1)}>↓</button>
        </li>;
      })}
    </ul>
    {message&&<p role="alert">{message}</p>}
    <button type="button" disabled={busy} onClick={add}>新增模板</button>
  </div>;
}
