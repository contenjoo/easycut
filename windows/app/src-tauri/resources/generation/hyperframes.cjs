'use strict';

const fs = require('node:fs');
const path = require('node:path');

// Keep this scene format in sync with the macOS HyperFramesScene renderer.
const prompt = `HyperFrames renders a silent HTML/GSAP motion graphic. For "source" supply a STRING containing ONLY JSON matching this example:
{"background":"#152540","layers":[{"kind":"ellipse","color":"#eebb55","x":5,"y":30,"width":18,"height":18,"toX":65,"toY":30,"start":0,"end":1},{"kind":"text","color":"#ffffff","text":"Example","fontSize":8,"x":10,"y":64,"width":80,"height":22}]}
Choose a background and 1–64 layers in back-to-front order. kind is text, rect or ellipse. All colors use six-digit #RRGGBB. x,y are top-left canvas percentages (-100 to 200); width,height are percentages (greater than 0, up to 200). Optional toX,toY default to x,y. Motion is smooth between start/end, which are fractions of total duration with 0 <= start < end <= 1, default 0/1. The layer is visible during that interval. Text is centered in the box; fontSize is a percentage of the shorter side (1–35, default 7). Use only these fields. Do not supply HTML, JavaScript, CSS, asset paths or commands.`;

function scene(source) {
  const invalid = () => { throw new Error('HyperFrames 장면의 레이어·색상·위치·시간 형식을 확인해 다시 생성하세요.'); };
  const color = value => typeof value === 'string' && value.length === 7 && /^#[0-9a-f]{6}$/i.test(value);
  const number = (value, min, max) => Number.isFinite(value) && min <= value && value <= max;
  let data;
  try { data = JSON.parse(source); } catch { invalid(); }
  if (!data || !color(data.background) || !Array.isArray(data.layers) || !data.layers.length || data.layers.length > 64) invalid();
  for (const layer of data.layers) {
    if (!layer || !['ellipse','rect','text'].includes(layer.kind) || !color(layer.color)) invalid();
    const start = layer.start ?? 0, end = layer.end ?? 1;
    if (!number(start,0,1) || !number(end,0,1) || start >= end ||
        ![layer.x,layer.y,layer.toX ?? layer.x,layer.toY ?? layer.y].every(v => number(v,-100,200)) ||
        ![layer.width,layer.height].every(v => number(v,0,200) && v > 0) ||
        !number(layer.fontSize ?? 7,1,35)) invalid();
    if (layer.text != null && typeof layer.text !== 'string') invalid();
    if (layer.kind === 'text' && (!layer.text?.trim() || [...layer.text].length > 1200)) invalid();
  }
  return data;
}

function writeProject(jobDir, modules, request, source) {
  const data = scene(source);
  const project = path.join(jobDir,'motion');
  fs.mkdirSync(project,{recursive:true});
  fs.copyFileSync(path.join(modules,'gsap','dist','gsap.min.js'),path.join(project,'gsap.min.js'));
  const elements = [], timeline = [];
  for (const [i,layer] of data.layers.entries()) {
    const start = (layer.start ?? 0)*request.duration, end = (layer.end ?? 1)*request.duration;
    const text = layer.kind === 'text' ? layer.text.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;') : '';
    const size = (layer.fontSize ?? 7)*Math.min(request.width,request.height)/100;
    const style = layer.kind === 'text'
      ? `color:${layer.color};font-size:${size}px`
      : `background:${layer.color};border-radius:${layer.kind === 'ellipse' ? '50%' : '0'}`;
    const frame = `left:${layer.x}%;top:${layer.y}%;width:${layer.width}%;height:${layer.height}%`;
    elements.push(`<div id="layer${i}" class="layer" style="${frame};${style}">${text}</div>`);
    const dx = ((layer.toX ?? layer.x)-layer.x)*request.width/100;
    const dy = ((layer.toY ?? layer.y)-layer.y)*request.height/100;
    timeline.push(`tl.set('#layer${i}',{visibility:'visible'},${start});`);
    timeline.push(`tl.to('#layer${i}',{x:${dx},y:${dy},duration:${end-start},ease:'power1.inOut'},${start});`);
    if (end < request.duration) timeline.push(`tl.set('#layer${i}',{visibility:'hidden'},${end});`);
  }
  const html = `<!doctype html><html><head><meta charset="utf-8"><title>EasyCut</title>
<style>*{box-sizing:border-box}html,body{margin:0}#stage{position:relative;overflow:hidden;width:${request.width}px;height:${request.height}px;background:${data.background}}
.layer{position:absolute;visibility:hidden;display:flex;align-items:center;justify-content:center;white-space:pre-wrap;overflow-wrap:anywhere;overflow:hidden;text-align:center;font:700 16px/1.12 'Malgun Gothic','Apple SD Gothic Neo',sans-serif}</style>
</head><body><main id="stage" data-composition-id="easycut" data-start="0" data-duration="${request.duration}" data-width="${request.width}" data-height="${request.height}" data-fps="${request.fps}">
${elements.join('\n')}
</main><script src="gsap.min.js"></script><script>
const tl=gsap.timeline({paused:true});
${timeline.join('\n')}
tl.to({},{duration:${request.duration}},0);
window.__timelines={easycut:tl};
</script></body></html>`;
  fs.writeFileSync(path.join(project,'index.html'),html,'utf8');
}

async function run(input, tools, args, runChild, timeout) {
  const cli = path.join(input.jobDir,'node_modules','hyperframes','bin','hyperframes.mjs');
  await runChild(process.execPath,[cli,...args],{
    cwd:input.jobDir, timeout,
    environment:{
      HYPERFRAMES_BROWSER_PATH:tools.browser,
      HYPERFRAMES_FFMPEG_PATH:tools.ffmpeg,
      HYPERFRAMES_FFPROBE_PATH:tools.ffprobe,
      HYPERFRAMES_NO_TELEMETRY:'1',
      HYPERFRAMES_NO_UPDATE_CHECK:'1',
    },
    genericError:'HyperFrames 렌더링에 실패했습니다. EasyCut 설치와 브라우저를 확인하세요.',
  });
}

async function previews(input, tools, request, destinations, runChild) {
  const dir = path.join(input.jobDir,'motion-previews');
  const count = Math.round(request.duration*request.fps);
  const times = [0.1,0.35,0.6,0.85].map(f => Math.floor(count*f)/request.fps);
  await run(input,tools,['snapshot','motion','--at',times.join(','),'--no-end','--output',dir],runChild,240000);
  const frames = fs.readdirSync(dir).filter(name => /^frame-\d+-.*\.png$/.test(name)).sort();
  if (frames.length !== destinations.length) throw new Error('HyperFrames 샘플 이미지 4장을 만들지 못했습니다.');
  frames.forEach((name,i) => fs.copyFileSync(path.join(dir,name),destinations[i]));
}

async function render(input, tools, request, destination, runChild) {
  await run(input,tools,['render','motion','--fps',String(request.fps),'--workers','1','--output',destination],runChild,1800000);
}

module.exports = {prompt,scene,writeProject,previews,render};
