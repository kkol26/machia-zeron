import {execFile} from 'node:child_process'
import {promisify} from 'node:util'
import {readdir,readFile} from 'node:fs/promises'
import {resolve,join} from 'node:path'

const dir = resolve('../screens')
const cli = resolve('node_modules/@elyx-design/cli/dist/cli.js')
const run = promisify(execFile)
async function catalog(){
  const entries=new Map()
  for(const file of (await readdir(dir)).sort()){
    if(/^\d+-[\w-]+--[\w-]+\.elyx$/.test(file)){
      entries.set(file,{file,ref:'screen'})
    }else if(/^\d\d-[a-z]+(-[a-z]+)*\.elyx$/.test(file)){
      const source=await readFile(join(dir,file),'utf8')
      const exports=[...source.matchAll(/^export\s+(\w+)\s*=\s*frame\b/gm)]
      exports.forEach(([,ref],i)=>{
        const slug=ref.replace(/[A-Z]/g,c=>'-'+c.toLowerCase())
        entries.set(file.slice(0,-5)+'--'+String(i+1).padStart(2,'0')+'-'+slug+'.elyx',{file,ref})
      })
    }
  }
  return entries
}
export default {
  server:{host:'127.0.0.1',port:5186,strictPort:true},
  plugins:[{
    name:'elyx-preview',
    async configureServer(server){
      const shots = new Map()
      let busy=false, pending=false, timer, version=0
      const notify=()=>server.ws.send({type:'custom',event:'studio:update',data:{}})
      async function refresh(){
        if(busy){pending=true;return}
        busy=true
        try {
          const entries=await catalog()
          const names=[...entries.keys()]
          const checks=new Map()
          for(const key of shots.keys()) if(!names.includes(key)) shots.delete(key)
          for(const name of names){
            shots.set(name,{...shots.get(name),name,busy:true,error:null})
          }
          notify()
          const queue=names.slice()
          async function worker(){
           while(queue.length){
            const name=queue.shift()
            try{
              const opts={windowsHide:true,timeout:30000}
              const {file,ref}=entries.get(name)
              const path=join(dir,file)
              if(!checks.has(file)) checks.set(file,run(process.execPath,[cli,'diagnostics',path],opts))
              const {stdout}=await checks.get(file)
              const report=JSON.parse(stdout)
              if(report.summary.errors) throw new Error(report.diagnostics.flatMap(d=>d.diagnostics.map(x=>x.message)).join('\n'))
              const {stdout:png}=await run(process.execPath,[cli,'render',path,'--ref',ref,'--no-annotations','--output','-'],{...opts,encoding:'buffer',maxBuffer:32*1024*1024})
              if(png.toString('ascii',1,4)!=='PNG') throw Error('Expected a PNG from Elyx')
              shots.set(name,{name,version:++version,png})
            }catch(e){
              shots.set(name,{...shots.get(name),busy:false,error:String(e.stderr||e.stdout||e.message).slice(0,1800)})
            }
            notify()
           }
          }
          await Promise.all(Array.from({length:3},worker))
        } finally {
          busy=false
          if(pending){pending=false;refresh()}
        }
      }
      server.watcher.add(dir)
      server.watcher.on('all',(_,path)=>{
        if(path.endsWith('.elyx')){
          clearTimeout(timer)
          timer=setTimeout(refresh,180)
        }
      })
      server.middlewares.use('/studio-api',(req,res)=>{
        const key=req.url.split('?')[0].slice(1)
        res.setHeader('Cache-Control','no-store')
        if(!key){
          res.setHeader('Content-Type','application/json')
          return res.end(JSON.stringify([...shots.values()].map(({png,...rest})=>rest)))
        }
        const shot=shots.get(key)
        if(!shot?.png){res.statusCode=404;return res.end()}
        res.setHeader('Content-Type','image/png')
        res.end(shot.png)
      })
      refresh()
    }
  }]
}

