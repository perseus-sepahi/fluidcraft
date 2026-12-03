import SwiftUI
import FluidCraftMesh
import FluidCraftPost

// The 3D view as one self-contained web page: the coloured surfaces, outline and lines of the
// current picture as binary data, and a small WebGL viewer (rotate, zoom, pan, legend). No
// libraries or network: it opens offline in any browser and can be sent as a single file.

extension Workspace {
    func exportWebPage(to url: URL) {
        do {
            let html = WebSceneExport.html(scene: scene, title: setup.title == "Untitled" ? "FluidCraft" : setup.title,
                                           caption: resultTime.map { timeLabel($0) } ?? "")
            try html.write(to: url, atomically: true, encoding: .utf8)
            let mb = Double(html.utf8.count) / 1_048_576
            log(String(format: "Saved interactive web page %@ (%.1f MB). Open it in any browser: drag to rotate, scroll to zoom, right-drag to pan.", url.path, mb))
        } catch { log("Could not save the web page: \(error)", .error) }
    }

    func chooseWebPage() {
        let p = NSSavePanel()
        p.allowedContentTypes = [.html]
        p.nameFieldStringValue = "\(setup.title == "Untitled" ? "FluidCraft" : setup.title) 3D.html"
        if p.runModal() == .OK, let u = p.url { exportWebPage(to: u) }
    }
}

enum WebSceneExport {
    static func b64<T>(_ a: [T]) -> String { a.withUnsafeBytes { Data($0).base64EncodedString() } }

    /// Merge meshes into one indexed triangle list (positions, values, indices).
    static func merge(_ meshes: [SurfaceMesh]) -> (p: [Float], v: [Float], i: [UInt32]) {
        var p: [Float] = [], v: [Float] = [], idx: [UInt32] = []
        for m in meshes where !m.isEmpty {
            let base = UInt32(p.count / 3)
            for q in m.positions { p += [q.x, q.y, q.z] }
            v += m.values.count == m.positions.count ? m.values : [Float](repeating: 0, count: m.positions.count)
            idx += m.triangles.map { $0 + base }
        }
        return (p, v, idx)
    }

    static func html(scene sc: SceneContent, title: String, caption: String) -> String {
        let colored = merge(sc.surfaces)
        let outline = merge(sc.flatSurfaces)
        var lp: [Float] = [], lv: [Float] = [], li: [UInt32] = []
        for l in sc.lines {
            let base = UInt32(lp.count / 3)
            for q in l.positions { lp += [q.x, q.y, q.z] }
            lv += l.values.count == l.positions.count ? l.values : [Float](repeating: 0, count: l.positions.count)
            li += l.segments.map { $0 + base }
        }
        let b = sc.bounds
        let data: [String: String] = [
            "sp": b64(colored.p), "sv": b64(colored.v), "si": b64(colored.i),
            "op": b64(outline.p), "oi": b64(outline.i),
            "lp": b64(lp), "lv": b64(lv), "li": b64(li),
            "cmap": b64(sc.colormap.table),
        ]
        let json = "{" + data.map { "\"\($0.key)\":\"\($0.value)\"" }.joined(separator: ",") + String(format: ",\"min\":%.9g,\"max\":%.9g,\"bands\":%d,\"twoD\":%d,\"lo\":[%.9g,%.9g,%.9g],\"hi\":[%.9g,%.9g,%.9g]}",
            sc.range.lowerBound, sc.range.upperBound, sc.bands, sc.twoDimensionalAxis ?? -1, b.min.x, b.min.y, b.min.z, b.max.x, b.max.y, b.max.z)
        let stops = sc.colormap.stops.map { String(format: "rgb(%d,%d,%d)", Int($0.x * 255), Int($0.y * 255), Int($0.z * 255)) }.joined(separator: ",")
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") }
        let field = esc(sc.colorField ?? "")
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(esc(title)) — 3D</title>
        <style>
        html, body { margin: 0; height: 100%; background: #f4f6f9; font: 13px -apple-system, "Helvetica Neue", Arial, sans-serif; color: #24292f; overflow: hidden; }
        canvas { width: 100%; height: 100%; display: block; touch-action: none; }
        #legend { position: absolute; left: 16px; top: 16px; background: rgba(255,255,255,.88); padding: 10px 12px; border-radius: 8px; box-shadow: 0 1px 4px rgba(0,0,0,.12); }
        #bar { width: 16px; height: 220px; background: linear-gradient(to top, \(stops)); border: 1px solid #8c959f; float: left; margin-right: 8px; }
        #ticks { height: 222px; display: flex; flex-direction: column; justify-content: space-between; font: 11px ui-monospace, Menlo, monospace; }
        #title { position: absolute; right: 16px; bottom: 12px; color: #57606a; text-align: right; }
        #help { position: absolute; right: 16px; top: 14px; color: #57606a; font-size: 12px; }
        @media (prefers-color-scheme: dark) { html, body { background: #1c1f24; color: #e6edf3; } #legend { background: rgba(30,33,38,.88); } #title, #help { color: #9da7b3; } }
        </style></head><body>
        <canvas id="c"></canvas>
        <div id="legend"><div style="font-weight:600;margin-bottom:6px">\(field)</div><div id="bar"></div><div id="ticks"></div></div>
        <div id="help">drag: rotate · scroll/pinch: zoom · right-drag or shift-drag: pan · double-click: reset</div>
        <div id="title"><b>\(esc(title))</b><br>\(esc(sc.title))\(caption.isEmpty ? "" : " · " + esc(caption))<br>FluidCraft · computed with OpenFOAM</div>
        <script>
        const D = \(json);
        function dec(s, T) { const b = atob(s); const u = new Uint8Array(b.length); for (let i = 0; i < b.length; i++) u[i] = b.charCodeAt(i); return new T(u.buffer); }
        const S = { p: dec(D.sp, Float32Array), v: dec(D.sv, Float32Array), i: dec(D.si, Uint32Array) };
        const O = { p: dec(D.op, Float32Array), i: dec(D.oi, Uint32Array) };
        const L = { p: dec(D.lp, Float32Array), v: dec(D.lv, Float32Array), i: dec(D.li, Uint32Array) };
        const ticks = document.getElementById('ticks');
        for (let k = 10; k >= 0; k--) { const d = document.createElement('div'); d.textContent = (D.min + (D.max - D.min) * k / 10).toExponential(3); ticks.appendChild(d); }
        if (!D.sp.length && !D.lp.length) document.getElementById('legend').style.display = 'none';

        const cv = document.getElementById('c');
        const gl = cv.getContext('webgl', { antialias: true }) || cv.getContext('experimental-webgl');
        if (!gl) document.body.innerHTML = '<p style="padding:20px">This browser has no WebGL.</p>';
        gl.getExtension('OES_element_index_uint');
        function normals(p, idx) {
            const n = new Float32Array(p.length);
            for (let t = 0; t < idx.length; t += 3) {
                const a = idx[t] * 3, b = idx[t + 1] * 3, c = idx[t + 2] * 3;
                const ux = p[b] - p[a], uy = p[b + 1] - p[a + 1], uz = p[b + 2] - p[a + 2];
                const vx = p[c] - p[a], vy = p[c + 1] - p[a + 1], vz = p[c + 2] - p[a + 2];
                const nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
                for (const k of [a, b, c]) { n[k] += nx; n[k + 1] += ny; n[k + 2] += nz; }
            }
            return n;
        }
        function buf(type, arr) { const b = gl.createBuffer(); gl.bindBuffer(type, b); gl.bufferData(type, arr, gl.STATIC_DRAW); return b; }
        const vs = `attribute vec3 p; attribute vec3 n; attribute float v; uniform mat4 m; uniform mat4 r; varying float fv; varying vec3 fn;
          void main() { gl_Position = m * vec4(p, 1.0); fv = v; fn = (r * vec4(n, 0.0)).xyz; }`;
        const fs = `precision mediump float; varying float fv; varying vec3 fn; uniform sampler2D cmap; uniform vec4 fc; uniform vec3 rng; uniform float lit;
          void main() { vec3 c; if (fc.a > 0.0) { c = fc.rgb; } else { float t = clamp((fv - rng.x) / max(rng.y - rng.x, 1e-30), 0.0, 1.0);
            if (rng.z > 0.5) t = (floor(min(t, 0.99999) * rng.z) + 0.5) / rng.z; c = texture2D(cmap, vec2(t, 0.5)).rgb; }
            if (lit > 0.5) { float d = abs(normalize(fn).z); c *= 0.45 + 0.55 * d; }
            gl_FragColor = vec4(c, fc.a > 0.0 ? fc.a : 1.0); }`;
        function sh(t, s) { const o = gl.createShader(t); gl.shaderSource(o, s); gl.compileShader(o); if (!gl.getShaderParameter(o, gl.COMPILE_STATUS)) console.error(gl.getShaderInfoLog(o)); return o; }
        const pr = gl.createProgram(); gl.attachShader(pr, sh(gl.VERTEX_SHADER, vs)); gl.attachShader(pr, sh(gl.FRAGMENT_SHADER, fs)); gl.linkProgram(pr); gl.useProgram(pr);
        const A = { p: gl.getAttribLocation(pr, 'p'), n: gl.getAttribLocation(pr, 'n'), v: gl.getAttribLocation(pr, 'v') };
        const U = { m: gl.getUniformLocation(pr, 'm'), r: gl.getUniformLocation(pr, 'r'), flat: gl.getUniformLocation(pr, 'fc'), rng: gl.getUniformLocation(pr, 'rng'), lit: gl.getUniformLocation(pr, 'lit') };
        const tex = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D, tex);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 256, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, dec(D.cmap, Uint8Array));
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        function obj(o, withValues) {
            if (!o.p.length) return null;
            return { p: buf(gl.ARRAY_BUFFER, o.p), n: buf(gl.ARRAY_BUFFER, o.i.length && o.i.length % 3 == 0 ? normals(o.p, o.i) : new Float32Array(o.p.length)),
                     v: buf(gl.ARRAY_BUFFER, withValues ? o.v : new Float32Array(o.p.length / 3)), i: buf(gl.ELEMENT_ARRAY_BUFFER, o.i), count: o.i.length };
        }
        const surf = obj(S, true), outl = obj(O, false), lines = obj(L, true);
        const lo = D.lo, hi = D.hi, ctr = [(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, (lo[2] + hi[2]) / 2];
        let ext = [hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]]; if (D.twoD >= 0) ext[D.twoD] = 0;
        const R = Math.max(Math.hypot(ext[0], ext[1], ext[2]) / 2, 1e-9);
        let yaw = -0.6, pitch = 0.45, zoom = 1, pan = [0, 0];
        function reset() { zoom = 1; pan = [0, 0]; if (D.twoD >= 0) { yaw = 0; pitch = 0; } else { yaw = -0.6; pitch = 0.45; } draw(); }
        function basis() {
            let dir, up = [0, 1, 0];
            if (D.twoD == 0) { dir = [1, 0, 0]; up = [0, 0, 1]; } else if (D.twoD == 1) { dir = [0, 1, 0]; up = [0, 0, 1]; } else if (D.twoD == 2) { dir = [0, 0, 1]; }
            else dir = [Math.cos(pitch) * Math.sin(yaw), Math.sin(pitch), Math.cos(pitch) * Math.cos(yaw)];
            const f = [-dir[0], -dir[1], -dir[2]];
            let r = [f[1] * up[2] - f[2] * up[1], f[2] * up[0] - f[0] * up[2], f[0] * up[1] - f[1] * up[0]];
            let rl = Math.hypot(r[0], r[1], r[2]); if (rl < 1e-5) { r = [1, 0, 0]; rl = 1; } r = r.map(x => x / rl);
            const u = [r[1] * f[2] - r[2] * f[1], r[2] * f[0] - r[0] * f[2], r[0] * f[1] - r[1] * f[0]];
            return { f, r, u };
        }
        function draw() {
            const dpr = window.devicePixelRatio || 1, w = cv.clientWidth * dpr, h = cv.clientHeight * dpr;
            if (cv.width != w || cv.height != h) { cv.width = w; cv.height = h; }
            gl.viewport(0, 0, w, h);
            const dark = window.matchMedia('(prefers-color-scheme: dark)').matches;
            gl.clearColor(dark ? .11 : .957, dark ? .12 : .965, dark ? .14 : .976, 1); gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
            gl.enable(gl.DEPTH_TEST); gl.enable(gl.BLEND); gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
            const { f, r, u } = basis();
            const c = [ctr[0] + (r[0] * pan[0] + u[0] * pan[1]) * R, ctr[1] + (r[1] * pan[0] + u[1] * pan[1]) * R, ctr[2] + (r[2] * pan[0] + u[2] * pan[1]) * R];
            const hh = R * 1.1 / zoom, ww = hh * w / h, near = -R * 10, far = R * 10;
            // orthographic view matrix (column-major)
            const sx = 1 / ww, sy = 1 / hh, sz = -2 / (far - near);
            const m = new Float32Array([
              sx * r[0], sy * u[0], sz * -f[0], 0,  sx * r[1], sy * u[1], sz * -f[1], 0,  sx * r[2], sy * u[2], sz * -f[2], 0,
              -sx * (r[0] * c[0] + r[1] * c[1] + r[2] * c[2]), -sy * (u[0] * c[0] + u[1] * c[1] + u[2] * c[2]), sz * (f[0] * c[0] + f[1] * c[1] + f[2] * c[2]) - (far + near) / (far - near), 1]);
            const rot = new Float32Array([r[0], u[0], -f[0], 0, r[1], u[1], -f[1], 0, r[2], u[2], -f[2], 0, 0, 0, 0, 1]);
            gl.uniformMatrix4fv(U.m, false, m); gl.uniformMatrix4fv(U.r, false, rot);
            gl.uniform3f(U.rng, D.min, D.max, D.bands);
            function bind(o) {
                gl.bindBuffer(gl.ARRAY_BUFFER, o.p); gl.enableVertexAttribArray(A.p); gl.vertexAttribPointer(A.p, 3, gl.FLOAT, false, 0, 0);
                gl.bindBuffer(gl.ARRAY_BUFFER, o.n); gl.enableVertexAttribArray(A.n); gl.vertexAttribPointer(A.n, 3, gl.FLOAT, false, 0, 0);
                gl.bindBuffer(gl.ARRAY_BUFFER, o.v); gl.enableVertexAttribArray(A.v); gl.vertexAttribPointer(A.v, 1, gl.FLOAT, false, 0, 0);
                gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, o.i);
            }
            const lit = D.twoD < 0 ? 1 : 0;
            if (surf) { bind(surf); gl.uniform4f(U.flat, 0, 0, 0, 0); gl.uniform1f(U.lit, lit); gl.drawElements(gl.TRIANGLES, surf.count, gl.UNSIGNED_INT, 0); }
            if (outl) { bind(outl); gl.depthMask(false); gl.uniform4f(U.flat, .62, .67, .74, surf || lines ? (D.twoD >= 0 ? .25 : .3) : 1); gl.uniform1f(U.lit, lit);
                        gl.drawElements(gl.TRIANGLES, outl.count, gl.UNSIGNED_INT, 0); gl.depthMask(true); }
            if (lines) { bind(lines); gl.uniform4f(U.flat, 0, 0, 0, 0); gl.uniform1f(U.lit, 0); gl.drawElements(gl.LINES, lines.count, gl.UNSIGNED_INT, 0); }
        }
        let drag = null;
        cv.addEventListener('contextmenu', e => e.preventDefault());
        cv.addEventListener('pointerdown', e => { drag = { x: e.clientX, y: e.clientY, pan: e.button == 2 || e.shiftKey || D.twoD >= 0 }; cv.setPointerCapture(e.pointerId); });
        cv.addEventListener('pointermove', e => {
            if (!drag || pinch) return;
            const dx = e.clientX - drag.x, dy = e.clientY - drag.y; drag.x = e.clientX; drag.y = e.clientY;
            if (drag.pan) { const s = 2.2 / cv.clientHeight / zoom; pan[0] -= dx * s; pan[1] += dy * s; }
            else { yaw -= dx * 0.008; pitch = Math.max(-1.55, Math.min(1.55, pitch + dy * 0.008)); }
            draw();
        });
        cv.addEventListener('pointerup', () => drag = null);
        cv.addEventListener('wheel', e => { e.preventDefault(); zoom = Math.max(0.05, Math.min(500, zoom * Math.exp(-e.deltaY * 0.0015))); draw(); }, { passive: false });
        cv.addEventListener('dblclick', reset);
        let pinch = null;
        cv.addEventListener('touchstart', e => { if (e.touches.length == 2) pinch = Math.hypot(e.touches[0].clientX - e.touches[1].clientX, e.touches[0].clientY - e.touches[1].clientY); });
        cv.addEventListener('touchmove', e => { if (pinch && e.touches.length == 2) { const d = Math.hypot(e.touches[0].clientX - e.touches[1].clientX, e.touches[0].clientY - e.touches[1].clientY);
            zoom = Math.max(0.05, Math.min(500, zoom * d / pinch)); pinch = d; draw(); } });
        cv.addEventListener('touchend', () => pinch = null);
        window.addEventListener('resize', draw);
        window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', draw);
        reset();
        </script></body></html>
        """
    }
}
