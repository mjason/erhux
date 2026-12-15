import MarkdownIt from 'markdown-it'
import katex from '@vscode/markdown-it-katex'
import tasks from 'markdown-it-task-lists'
import 'katex/dist/katex.min.css'
const md=new MarkdownIt({html:false}).use(katex,{trust:false}).use(tasks)
const fence=md.renderer.rules.fence
md.renderer.rules.fence=(t,i,...rest)=>t[i].info.trim()==='mermaid'?'<pre class="mermaid">'+md.utils.escapeHtml(t[i].content)+'</pre>':fence(t,i,...rest)
// Use the editor's native Tree-sitter queries. Source always stays in text nodes.
async function styleCode(code) {
 const label = Array.from(code.classList).find(name => name.startsWith('language-'))
 if (!label || code.textContent.length >= 300000) return
 const source = code.textContent
 const spans = await webkit.messageHandlers.reviewSyntax.postMessage([label.slice(9), source])
 if (!spans.length) return
 const fragment = document.createDocumentFragment()
 let offset = 0
 for (const [start, length, kind] of spans) {
   fragment.append(source.slice(offset, start))
   const span = document.createElement('span')
   span.className = 'syntax-' + kind
   offset = start + length
   span.textContent = source.slice(start, offset)
   fragment.append(span)
 }
 fragment.append(source.slice(offset))
 code.replaceChildren(fragment)
}

window.renderReview=text=>{
 const main=document.querySelector('main')
 main.innerHTML=md.render(text)
 main.querySelectorAll('pre > code').forEach(code => styleCode(code).catch(() => {}))
 const toc=document.querySelector('details')
 main.querySelectorAll('h1,h2,h3').forEach((h,i)=>{h.id='s'+i;const a=document.createElement('a');a.href='#'+h.id;a.textContent=h.textContent;toc.append(a)})
 if(!toc.querySelector('a'))toc.remove()
 main.querySelectorAll('pre:not(.mermaid)').forEach(p=>{const b=document.createElement('button');b.textContent='复制';b.onclick=()=>{webkit.messageHandlers.copyCode.postMessage(p.querySelector('code').textContent);b.textContent='已复制'};p.prepend(b)})
 if(main.querySelector('.mermaid')){mermaid.initialize({theme:'dark',startOnLoad:false,securityLevel:'strict'});mermaid.run()}
}
