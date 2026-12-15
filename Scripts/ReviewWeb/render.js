import MarkdownIt from 'markdown-it'
import katex from '@vscode/markdown-it-katex'
import tasks from 'markdown-it-task-lists'
import hljs from 'highlight.js/lib/common'
import 'katex/dist/katex.min.css'
import 'highlight.js/styles/github-dark.css'
const md=new MarkdownIt({html:false,highlight:(s,lang)=>hljs.getLanguage(lang)?hljs.highlight(s,{language:lang}).value:''}).use(katex,{trust:false}).use(tasks)
const fence=md.renderer.rules.fence
md.renderer.rules.fence=(t,i,...rest)=>t[i].info.trim()==='mermaid'?'<pre class="mermaid">'+md.utils.escapeHtml(t[i].content)+'</pre>':fence(t,i,...rest)
window.renderReview=text=>{
 const main=document.querySelector('main')
 main.innerHTML=md.render(text)
 const toc=document.querySelector('details')
 main.querySelectorAll('h1,h2,h3').forEach((h,i)=>{h.id='s'+i;const a=document.createElement('a');a.href='#'+h.id;a.textContent=h.textContent;toc.append(a)})
 if(!toc.querySelector('a'))toc.remove()
 main.querySelectorAll('pre:not(.mermaid)').forEach(p=>{const b=document.createElement('button');b.textContent='复制';b.onclick=()=>{webkit.messageHandlers.copyCode.postMessage(p.querySelector('code').textContent);b.textContent='已复制'};p.prepend(b)})
 if(main.querySelector('.mermaid')){mermaid.initialize({theme:'dark',startOnLoad:false,securityLevel:'strict'});mermaid.run()}
}
