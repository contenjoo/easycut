"""EasyCut local English subtitle removal. LaMa ONNX by Carve (Apache-2.0)."""
import io
import re
import sys
import av
import numpy as np
import objc
import Vision
from Foundation import NSData, NSDictionary
import onnxruntime as ort
from PIL import Image, ImageDraw

ort.disable_telemetry_events()


def regions(image, top, bottom):
    w, h = image.size
    y0, y1 = round(top*h/100), round(bottom*h/100)
    data = io.BytesIO()
    image.crop((0, y0, w, y1)).save(data, "PNG")
    boxes = []
    with objc.autorelease_pool():
        req = Vision.VNRecognizeTextRequest.alloc().init()
        req.setRecognitionLanguages_(["en-US", "ko-KR"])
        req.setUsesLanguageCorrection_(False)
        handler = Vision.VNImageRequestHandler.alloc().initWithData_options_(NSData.dataWithBytes_length_(data.getvalue(), data.tell()), NSDictionary.dictionary())
        ok, error = handler.performRequests_error_([req], None)
        if not ok:
            raise RuntimeError(str(error))
        for obs in req.results():
            candidates = obs.topCandidates_(1)
            if not candidates or candidates[0].confidence() < .35:
                continue
            text = str(candidates[0].string())
            if not re.search('[A-Za-z]', text) or any(c.isalpha() and not c.isascii() for c in text):
                continue
            (x, y), (bw, bh) = obs.boundingBox()
            pad = max(3, round(bh*(y1-y0)*.18))
            boxes.append((max(0, int(x*w)-pad), max(y0, int(y1-(y+bh)*(y1-y0))-pad),
                          min(w, round((x+bw)*w)+pad), min(y1, round(y1-y*(y1-y0))+pad)))
    return boxes


def restore(image, boxes, model):
    # Keep unmasked pixels unchanged before encoding.
    left, top = min(b[0] for b in boxes), min(b[1] for b in boxes)
    right, bottom = max(b[2] for b in boxes), max(b[3] for b in boxes)
    margin = max(48, (bottom-top)//2)
    rect = (max(0, left-margin), max(0, top-margin),
            min(image.width, right+margin), min(image.height, bottom+margin))
    crop = image.crop(rect)
    mask = Image.new("L", crop.size)
    draw = ImageDraw.Draw(mask)
    for x, y, r, b in boxes:
        draw.rectangle((x-rect[0], y-rect[1], r-rect[0]-1, b-rect[1]-1), 255)
    rgb = np.asarray(crop.resize((512, 512)), np.float32).transpose(2, 0, 1)/255
    alpha = np.asarray(mask.resize((512, 512), Image.Resampling.NEAREST), np.float32)/255
    pred = model.run(None, {"image": rgb[None], "mask": alpha[None, None]})[0][0]
    patch = Image.fromarray(pred.transpose(1, 2, 0).clip(0, 255).astype("uint8"))
    image.paste(patch.resize(crop.size), rect[:2], mask)


def run(source, output, weights, top, bottom):
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = 4
    model = ort.InferenceSession(weights, opts, providers=["CPUExecutionProvider"])
    hits = 0
    with av.open(source) as src, open(output, "xb") as file, av.open(file, "w", format="mov") as dst:
        video = src.streams.video[0]
        out = dst.add_stream("libx264", rate=video.average_rate or 30)
        out.cctx.width, out.cctx.height = video.cctx.width, video.cctx.height
        out.cctx.pix_fmt = "yuv420p"
        out.cctx.options = {"crf": "15", "preset": "fast"}
        out.codec_context.time_base = video.time_base
        audio = {a.index: dst.add_stream_from_template(a) for a in src.streams.audio}
        for packet in src.demux(video, *src.streams.audio):
            if packet.stream.index in audio:
                if packet.dts is not None:
                    packet.stream = audio[packet.stream.index]
                    dst.mux(packet)
                continue
            for frame in packet.decode():
                if frame.rotation or frame.color_trc in (16, 18):
                    raise ValueError("회전 메타데이터가 있는 영상과 HDR은 지원하지 않습니다.")
                image = frame.to_image()
                boxes = regions(image, int(top), int(bottom))
                if boxes:
                    hits += 1
                    restore(image, boxes, model)
                    new = av.VideoFrame.from_image(image)
                    new.pts, new.time_base = frame.pts, frame.time_base
                    frame = new
                for p in out.encode(frame):
                    dst.mux(p)
        for p in out.encode():
            dst.mux(p)
    if not hits:
        raise ValueError("영문 자막을 찾지 못했습니다. 탐색 범위를 조정하세요.")
    print(hits)


if __name__ == "__main__":
    try:
        run(*sys.argv[1:])
    except Exception as exc:
        sys.exit(str(exc))
