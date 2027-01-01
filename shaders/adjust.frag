#version 460 core
#include <flutter/runtime_effect.glsl>

precision highp float;

// Every uniform is a vec4 so there is no padding for a graphics backend to disagree on.
uniform vec4 uRowX;   // xyz: output pixel -> source u,  w: sharpen step in u
uniform vec4 uRowY;   // xyz: output pixel -> source v,  w: sharpen step in v
uniform vec4 uLight;  // exposure, contrast, highlights, shadows
uniform vec4 uColor;  // temperature, tint, saturation, vibrance
uniform vec4 uDetail; // sharpen, texture, clarity, denoise
uniform vec4 uTone;   // whites, blacks
uniform sampler2D uTex;

out vec4 fragColor;

// Rec. 709 / sRGB luminance weights; valid on linear light.
const vec3 LUMA = vec3(0.2126, 0.7152, 0.0722);

// ---- Transfer functions: the exact sRGB curve, not a 2.2 power ----
vec3 toLinear(vec3 c) {
  c = max(c, 0.0);
  return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c));
}
float toLinear1(float c) {
  c = max(c, 0.0);
  return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
}
float toSrgb1(float c) {
  c = max(c, 0.0);
  return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}
vec3 toSrgb(vec3 c) {
  c = max(c, 0.0);
  return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));
}

// ---- OKLab: a perceptual space, so saturation moves chroma without shifting hue ----
vec3 toOklab(vec3 c) {
  vec3 lms = vec3(
    dot(c, vec3(0.4122214708, 0.5363325363, 0.0514459929)),
    dot(c, vec3(0.2119034982, 0.6806995451, 0.1073969566)),
    dot(c, vec3(0.0883024619, 0.2817188376, 0.6299787005)));
  lms = sign(lms) * pow(abs(lms), vec3(1.0 / 3.0));
  return vec3(
    dot(lms, vec3(0.2104542553, 0.7936177850, -0.0040720468)),
    dot(lms, vec3(1.9779984951, -2.4285922050, 0.4505937099)),
    dot(lms, vec3(0.0259040371, 0.7827717662, -0.8086757660)));
}
vec3 fromOklab(vec3 l) {
  vec3 lms = vec3(
    dot(l, vec3(1.0, 0.3963377774, 0.2158037573)),
    dot(l, vec3(1.0, -0.1055613458, -0.0638541728)),
    dot(l, vec3(1.0, -0.0894841775, -1.2914855480)));
  lms = lms * lms * lms;
  return vec3(
    dot(lms, vec3(4.0767416621, -3.3077115913, 0.2309699292)),
    dot(lms, vec3(-1.2684380046, 2.6097574011, -0.3413193965)),
    dot(lms, vec3(-0.0041960863, -0.7034186147, 1.7076147010)));
}

// Mean of 8 samples on a circle of radius r (in texture coordinates) around uv.
// shortcut: 8-tap ring, switch to a two-pass blur if halos show
vec3 ring(vec2 uv, vec2 r) {
  vec2 d = r * 0.7071;
  return (texture(uTex, uv + vec2(r.x, 0.0)).rgb + texture(uTex, uv - vec2(r.x, 0.0)).rgb +
          texture(uTex, uv + vec2(0.0, r.y)).rgb + texture(uTex, uv - vec2(0.0, r.y)).rgb +
          texture(uTex, uv + d).rgb + texture(uTex, uv - d).rgb +
          texture(uTex, uv + vec2(d.x, -d.y)).rgb + texture(uTex, uv + vec2(-d.x, d.y)).rgb) * 0.125;
}

// Gamma-encoded luma: close to how bright a pixel looks, used for detail masks.
float luma(vec3 c) { return dot(c, LUMA); }

// Contrast as an S-curve around a pivot that keeps black at black and white at white,
// like Lightroom's, instead of a straight stretch that clips both ends.
float sCurve(float p, float pivot, float g) {
  float q = clamp(p, 0.0, 1.0);
  float y = q < pivot
      ? pivot * pow(q / pivot, g)
      : 1.0 - (1.0 - pivot) * pow((1.0 - q) / (1.0 - pivot), g);
  return y + (p - q); // light above white (after exposure) passes through for the shoulder
}

// Cheap hash for dither, so smooth skies and walls do not band in 8-bit output.
float hash(vec2 p) {
  return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453);
}

void main() {
  vec2 frag = FlutterFragCoord().xy;
  vec3 p3 = vec3(frag, 1.0);
  vec2 uv = vec2(dot(uRowX.xyz, p3), dot(uRowY.xyz, p3));
  if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
    fragColor = vec4(0.0, 0.0, 0.0, 1.0);
    return;
  }
  vec2 t = vec2(uRowX.w, uRowY.w);

  float exposure = uLight.x, contrast = uLight.y, highlights = uLight.z, shadows = uLight.w;
  float temperature = uColor.x, tint = uColor.y, saturation = uColor.z, vibrance = uColor.w;
  float sharpen = uDetail.x, texAmt = uDetail.y, clarity = uDetail.z, denoise = uDetail.w;
  float whites = uTone.x, blacks = uTone.y;

  // ================= Detail (on the encoded image, like the source file) =================
  vec3 c = texture(uTex, uv).rgb;
  vec3 n = texture(uTex, uv - vec2(0.0, t.y)).rgb;
  vec3 s = texture(uTex, uv + vec2(0.0, t.y)).rgb;
  vec3 e = texture(uTex, uv + vec2(t.x, 0.0)).rgb;
  vec3 w = texture(uTex, uv - vec2(t.x, 0.0)).rgb;

  // Noise reduction: average with neighbours that look alike, so grain fades but edges
  // stay. Runs before sharpen so sharpen does not lift the grain again.
  // shortcut: 17-tap bilateral, switch to a real NLM pass if heavy high-ISO noise remains
  if (denoise > 0.0) {
    float sigma = 0.02 + 0.10 * denoise; // how different a neighbour may be and still count
    vec3 sum = c;
    float wsum = 1.0;
    for (int i = 0; i < 16; i++) {
      float a = float(i) * 0.7853982; // 8 directions, two rings
      float r = i < 8 ? 1.5 : 3.0;
      vec3 q = texture(uTex, uv + vec2(cos(a), sin(a)) * r * t).rgb;
      vec3 d = q - c;
      float k = exp(-dot(d, d) / (2.0 * sigma * sigma));
      sum += q * k;
      wsum += k;
    }
    vec3 soft = sum / wsum;
    c = mix(c, soft, denoise);
    n = mix(n, soft, denoise);
    s = mix(s, soft, denoise);
    e = mix(e, soft, denoise);
    w = mix(w, soft, denoise);
  }

  // Sharpen, texture and clarity change brightness only (the same amount on R, G and B),
  // so they never add colour fringes, and each is capped so edges do not get halos.
  float L = luma(c);
  if (sharpen > 0.0) {
    float lap = 4.0 * L - luma(n) - luma(s) - luma(e) - luma(w);
    // Detail mask: flat areas (noise) get less sharpening than real edges.
    float edge = smoothstep(0.004, 0.03, abs(lap));
    c += clamp(sharpen * 0.9 * lap * edge, -0.12, 0.12);
  }
  if (texAmt != 0.0) {
    float d = L - luma(ring(uv, 4.0 * t));
    c += clamp(texAmt * 0.8 * d, -0.1, 0.1);
  }
  if (clarity != 0.0) {
    float d = L - luma(ring(uv, 24.0 * t));
    float mid = 1.0 - abs(2.0 * L - 1.0); // midtones only, like Lightroom
    c += clamp(clarity * 0.6 * d * mid, -0.15, 0.15);
  }

  // ================= Light and colour, in linear light =================
  vec3 lin = toLinear(c);

  // White balance: channel gains, then scaled so overall brightness stays the same.
  // Warm = more red and a little green (amber, not pink), less blue; tint moves green/magenta.
  vec3 wb = vec3(exp2(0.30 * temperature), exp2(0.08 * temperature - 0.25 * tint), exp2(-0.45 * temperature));
  wb /= dot(wb, LUMA);
  lin *= wb;

  // Exposure in stops, the way a camera does it.
  float gain = exp2(exposure);
  lin *= gain;

  // Tone controls work on perceived brightness (gamma-encoded luminance) and are applied
  // as one brightness gain, so colours keep their hue and saturation.
  float Y = max(dot(lin, LUMA), 1e-6);
  float p = toSrgb1(Y);

  // Highlights and shadows look at the neighbourhood as well as the pixel (like Lightroom's
  // local tone mapping), so a dark face in a bright room lifts without flattening detail.
  float local = p;
  if (highlights != 0.0 || shadows != 0.0) {
    float near = luma(ring(uv, 8.0 * t)), far = luma(ring(uv, 32.0 * t));
    float around = toSrgb1(toLinear1(0.5 * (near + far)) * gain);
    local = mix(p, around, 0.5);
  }
  if (shadows != 0.0) {
    float zone = (1.0 - smoothstep(0.0, 0.7, local));
    zone *= zone;
    float k = shadows > 0.0 ? 1.1 : 0.7;
    p += shadows * k * zone * p * (1.0 - clamp(p, 0.0, 1.0)) * 1.6;
  }
  if (highlights != 0.0) {
    float zone = smoothstep(0.35, 1.0, local);
    if (highlights < 0.0) {
      // Recovery: pulls bright areas down, including light pushed past white by exposure.
      p -= -highlights * 0.18 * zone * p;
    } else {
      p += highlights * 0.25 * zone * (1.0 - clamp(p, 0.0, 1.0));
    }
  }
  if (whites != 0.0) {
    p += whites * 0.22 * smoothstep(0.5, 1.0, clamp(p, 0.0, 1.2));
  }
  if (blacks != 0.0) {
    float zone = 1.0 - smoothstep(0.0, 0.4, clamp(p, 0.0, 1.0));
    p += blacks * 0.12 * zone;
  }
  if (contrast != 0.0) {
    float g = contrast > 0.0 ? 1.0 + contrast * 0.75 : 1.0 / (1.0 - contrast * 0.75);
    p = sCurve(p, 0.46, g);
  }
  float Y2 = toLinear1(max(p, 0.0));
  // A gain on near-black pixels would blow up their noise and colour, so there the change
  // is added as grey instead (that is also what lets Blacks lift pure black).
  lin = mix(lin + (Y2 - Y), lin * (Y2 / Y), smoothstep(0.0, 0.02, Y));

  // Saturation and vibrance in OKLab: chroma changes, lightness and hue do not.
  if (saturation != 0.0 || vibrance != 0.0) {
    vec3 lab = toOklab(max(lin, 0.0));
    float C = length(lab.yz);
    float f = 1.0 + saturation;
    if (vibrance != 0.0) {
      // Vibrance boosts dull colours most and spares skin (warm hues) from turning orange.
      float dull = 1.0 - smoothstep(0.0, 0.2, C);
      float hue = atan(lab.z, lab.y); // radians
      float skin = smoothstep(0.25, 0.55, hue) * (1.0 - smoothstep(0.9, 1.3, hue));
      float protect = vibrance > 0.0 ? 1.0 - 0.6 * skin : 1.0;
      f *= 1.0 + vibrance * (0.35 + 0.9 * dull) * protect;
    }
    lab.yz *= max(f, 0.0);
    lin = fromOklab(lab);
  }

  // Colours pushed outside the screen's range are pulled back toward their own brightness
  // (grey of the same luminance), so a bright skin tone does not turn yellow when it clips.
  float Yf = dot(lin, LUMA);
  float lo = min(lin.r, min(lin.g, lin.b));
  if (lo < 0.0) {
    lin = Yf + (lin - Yf) * (Yf / max(Yf - lo, 1e-6));
  }

  // Highlight shoulder: when the photo is brightened, the top rolls off smoothly into white
  // instead of hitting a hard edge. At 0 exposure nothing below white is touched.
  float knee = 1.0 - 0.25 * clamp(max(exposure, 0.0) + max(whites, 0.0) * 0.5 + max(shadows, 0.0) * 0.3, 0.0, 1.0);
  float m = max(lin.r, max(lin.g, lin.b));
  if (m > knee && knee < 1.0) {
    float m2 = knee + (1.0 - knee) * (1.0 - exp(-(m - knee) / (1.0 - knee)));
    lin *= m2 / m;
    m = m2;
  }
  if (m > 1.0) {
    Yf = dot(lin, LUMA);
    lin = Yf >= 1.0 ? vec3(1.0) : Yf + (lin - Yf) * ((1.0 - Yf) / (m - Yf));
  }

  c = toSrgb(lin);
  c += (hash(frag) - 0.5) / 255.0; // dither
  fragColor = vec4(clamp(c, 0.0, 1.0), 1.0);
}
