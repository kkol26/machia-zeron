import React,{useState,useEffect,useRef} from 'react'
import {createRoot} from 'react-dom/client'
import {PanelsTopLeft,PanelRight,Minus,Plus,Maximize,Scan,ChevronLeft,ChevronRight,Layers,Download,Component,SwatchBook,Type,Ruler,Shapes,Monitor,ChevronDown} from 'lucide-react'
import './style.css'

const title=s=>s.split('-').map(w=>w.charAt(0).toUpperCase()+w.slice(1)).join(' ')
function App(){
  const [items,set]=useState([]),[selection,select]=useState(location.hash.slice(1))
  const [side,toggle]=useState(localStorage.library!=='hidden'),[zoom,scale]=useState(null)
  const [box,size]=useState([1,1]),[image,show]=useState(null)
  const view=useRef(),drag=useRef()
  useEffect(()=>{
    let seq=0
    async function update(){
      const id=++seq
      const data=await fetch('/studio-api/').then(r=>r.json())
      if(id===seq)set(data.sort((a,b)=>a.name.localeCompare(b.name)).map(item=>{
        const [group,variant]=item.name.slice(0,-5).split('--')
        const id=Number(group.slice(0,2))
        const label=({0:'Workspace',1:'Chat planning'})[id]||title(group.slice(3))
        const section=id>=90?'Foundations':id>=80?'Components':id===0?'Current Machia':
          ({1:'1.1 · Selection',2:'1.2 · Dependencies',3:'1.3 · Lifecycle'})[Math.floor(id/10)]||'Single player'
        return {...item,group,label,section,id,variant:title(variant.replace(/^\d+-/,''))}
      }))
    }
    update()
    import.meta.hot.on('studio:update',update)
    const ro=new ResizeObserver(([{contentRect:r}])=>size([r.width,r.height]))
    ro.observe(view.current)
    return ()=>{ro.disconnect();import.meta.hot.off('studio:update',update)}
  },[])
  const current=items.find(x=>x.name===selection)||items[0]
  const groups=items.filter((x,i)=>!i||items[i-1].group!==x.group)
  const variants=items.filter(x=>x.group===current?.group)
  const index=groups.findIndex(x=>x.group===current?.group)
  const url=current?.version?'/studio-api/'+current.name+'?v='+current.version:null
  useEffect(()=>{
    if(!url){show(null);return}
    const img=new Image()
    img.onload=()=>show({url,w:img.width,h:img.height,name:current.name})
    img.src=url
    return ()=>{img.onload=null}
  },[url])
  const shot=image?.name===current?.name?image:null
  const fit=shot?Math.max(.04,Math.min((box[0]-44)/shot.w,(box[1]-54)/shot.h,1)):1
  const ratio=zoom??fit
  function go(x){
    select(x.name);location.replace('#'+x.name)
    scale(null)
    view.current.scrollTo(0,0)
  }
  function change(k){scale(Math.min(4,Math.max(.05,ratio*k)))}
  return <>
    <header><b><Layers size={19}/> Machia <span>Studio</span></b><i/>
      <small aria-live="polite">{current?.error?'Render failed':items.some(x=>x.busy)?'Rendering…':'Local'}</small>
      <button title="Toggle library" aria-expanded={side} onClick={()=>{localStorage.library=side?'hidden':'visible';toggle(!side)}}><PanelRight/></button>
    </header>
    <section>
      {side&&<aside aria-label="Design library">
        <div className="library"><Layers size={15}/>Library</div>
        {[...new Set(groups.map(x=>x.section))].map(section=>
          <details key={section} open>
            <summary><ChevronDown size={14}/>{section}</summary>
            {groups.filter(x=>x.section===section).map(x=>{
              const Icon=({0:Monitor,90:SwatchBook,91:Type,92:Ruler,93:Shapes})[x.id]||(x.id>=10?Component:PanelsTopLeft)
              const entries=items.filter(y=>y.group===x.group)
              return <button key={x.group} aria-current={x.group===current.group?'page':undefined}
                className={x.group===current.group?'active':''} onClick={()=>go(x)}>
                <Icon/><span>{x.label}</span><i/>{entries.some(y=>y.error)?'!':entries.length>1?entries.length:null}
              </button>
            })}
          </details>)}
      </aside>}
      <main>
        <nav><button title="Previous screen" disabled={!index||index<0} onClick={()=>go(groups[index-1])}><ChevronLeft/></button>
        <strong>{current?.label||'Screens'}</strong>
        <button title="Next screen" disabled={index>=groups.length-1} onClick={()=>go(groups[index+1])}><ChevronRight/></button>
        <i/>{url&&<a title="Save PNG" href={url} download={current.name+'.png'}><Download/></a>}</nav>
        <div className="states">{variants.map(x=><button key={x.name} aria-pressed={current===x} onClick={()=>go(x)} className={current===x?'active':''}>{x.variant}</button>)}</div>
        {current?.error&&<pre role="alert">{shot?'Showing last good render. ':''}{current.error}</pre>}
        <div ref={view} className="canvas" onPointerDown={e=>{
          e.currentTarget.setPointerCapture(e.pointerId)
          drag.current=[e.clientX+view.current.scrollLeft,e.clientY+view.current.scrollTop]
        }} onLostPointerCapture={()=>drag.current=null}
        onPointerMove={e=>{if(drag.current)view.current.scrollTo(drag.current[0]-e.clientX,drag.current[1]-e.clientY)}}
        onDoubleClick={()=>scale(zoom?null:1)}>
          <article>{shot?<img draggable="false" src={shot.url} width={shot.w*ratio} alt={current.label+' '+current.variant}/>:current?.error?'Fix the design to retry':current?'Rendering…':'No screens found'}</article>
        </div>
        <footer><span>{shot&&shot.w+' × '+shot.h}</span><i/>
          <button title="Zoom out" onClick={()=>change(.8)}><Minus/></button>
          <button title="Actual size" onClick={()=>scale(1)}>{Math.round(ratio*100)}%</button>
          <button title="Zoom in" onClick={()=>change(1.25)}><Plus/></button>
          <button title="Fit to canvas" onClick={()=>scale(null)}><Scan/> Fit</button>
          <button title="Toggle full screen" onClick={()=>document.fullscreenElement?document.exitFullscreen():document.documentElement.requestFullscreen()}><Maximize/></button>
        </footer>
      </main>
    </section>
  </>
}
createRoot(document.querySelector('#root')).render(<App/>)
