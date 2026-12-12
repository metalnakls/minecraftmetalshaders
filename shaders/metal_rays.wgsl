// Adapted from mcopt-shade 2.0.1 taa.metal and vl.metal (Apache-2.0).
// Horizon uses camera-relative coordinates, reverse camera depth and forward shadow depth.
struct Frame {
    inverse: mat4x4<f32>,
    previous: mat4x4<f32>,
    shadow: mat4x4<f32>,
    camera: vec4<f32>, // altitude, ray strength, rain, fog density
    sun: vec4<f32>, // direction toward light and shadow distortion
    light: vec4<f32>, // direct radiance and history validity
    cloud_u: vec4<f32>,
    cloud_v: vec4<f32>,
    cloud_layer: vec4<f32>,
    mode: vec4<f32>, // x: jittered camera depth
}
@group(0) @binding(0) var<uniform> f: Frame;
@group(0) @binding(1) var depth: texture_depth_2d;
@group(0) @binding(2) var previous_layers: texture_2d<f32>;
@group(0) @binding(3) var shadow: texture_depth_2d;
@group(0) @binding(4) var layers: texture_2d<f32>;
@group(0) @binding(5) var near_air: texture_2d<f32>;
@group(0) @binding(6) var far_air: texture_2d<f32>;

@group(0) @binding(7) var cloud_shadow: texture_2d<f32>;

@vertex fn triangle(@builtin(vertex_index) i:u32) -> @builtin(position) vec4<f32> {
    let p = vec2<f32>(f32((i << 1u) & 2u), f32(i & 2u));
    return vec4(p * 2.0 - 1.0, 0.0, 1.0);
}
fn relative(uv:vec2<f32>, z:f32) -> vec3<f32> {
    let h = f.inverse * vec4(uv * vec2(2.,-2.) + vec2(-1.,1.),z,1.);
    return h.xyz / max(h.w,1e-7);
}
fn distance_at(p:vec2<i32>) -> f32 {
    let size = vec2<i32>(textureDimensions(depth));
    let px = clamp(p, vec2(0), size-1);
    let z = textureLoad(depth,px,0);
    if z <= 0.0 { return 65000.0; }
    return min(length(relative((vec2<f32>(px)+0.5)/vec2<f32>(size),z)),60000.0);
}
fn same(a:f32,b:f32) -> bool { return abs(a-b) < 0.15 + 0.05 * max(a,b); }

// RGBA16F stores current near distance, resolved near coverage, near and far distance.
@fragment fn resolve_depth(@builtin(position) pos:vec4<f32>) -> @location(0) vec4<f32> {
    let size = vec2<f32>(textureDimensions(depth));
    let px = vec2<i32>(pos.xy);
    let uv = pos.xy / size;
    let center = distance_at(px);
    let sample4 = vec4(center, distance_at(px+vec2(1,0)), distance_at(px+vec2(0,1)),distance_at(px+vec2(1,1)));
    var n = min(min(sample4.x,sample4.y),min(sample4.z,sample4.w));
    var b = max(max(sample4.x,sample4.y),max(sample4.z,sample4.w));
    let edge = b > n*1.25+0.5;
    var w = 1.0;
    var sampled=1.0;
    if edge {
        let split=sqrt(n*b);
        w=dot(select(vec4(0.),vec4(0.25),sample4<=vec4(split)),vec4(1.));
        sampled=select(w,select(0.,1.,center<=split),f.mode.x>0.5);
    } else { n = center; b = center; }
    let dir = normalize(relative(uv,0.01));
    let old = f.previous * vec4(dir*min(center,65000.),1.);
    let prev_uv = old.xy / max(old.w,0.0001) * vec2(0.5,-0.5)+0.5;
    if f.light.w > 0.5 && old.w>0.0 && all(prev_uv>=vec2(0.)) && all(prev_uv<vec2(1.)) {
        let h = textureLoad(previous_layers,vec2<i32>(prev_uv*size),0);
        let still = length((prev_uv-uv)*size)<0.5;
        let alpha = select(0.30,select(0.25,0.07,edge),still);
        if h.w > h.z*1.22+0.5 && (same(center,h.z)||same(center,h.w)) {
            let foreground = same(center,h.z);
            w = mix(h.y,select(select(0.,1.,foreground),sampled,edge),alpha);
            if !edge { n=h.z; b=h.w; }
            if foreground { n=mix(h.z,center,0.25); } else { b=mix(h.w,center,0.25); }
        } else if edge && (same(h.z,n)||same(h.z,b)) {
            w=mix(select(0.,1.,same(h.z,n)),sampled,alpha);
        }
    }
    if w>0.985 { b=n; w=1.; } else if w<0.015 { n=b; w=1.; }
    return vec4(center,w,n,b);
}

fn cloud_visibility(p:vec3<f32>) -> f32 {
    let uv=vec2(dot(f.cloud_u,vec4(p,1.)),dot(f.cloud_v,vec4(p,1.)));
    let edge=abs(uv-0.5);
    let weight=f.cloud_layer.z*clamp((0.5-max(edge.x,edge.y))*12.,0.,1.)*(1.-smoothstep(f.cloud_layer.x-16.,f.cloud_layer.x+40.,p.y));
    if weight<=0. {return 1.;}
    let size=vec2<i32>(textureDimensions(cloud_shadow));
    return mix(1.,textureLoad(cloud_shadow,clamp(vec2<i32>(uv*vec2<f32>(size)),vec2(0),size-1),0).r,weight);
}
fn visibility(p:vec3<f32>) -> f32 {
    let h = f.shadow * vec4(p,1.);
    let xy=h.xy/(length(h.xy)*f.sun.w+1.-f.sun.w);
    let uv=xy*vec2(.5,-.5)+.5;
    if any(uv<vec2(0.)) || any(uv>=vec2(1.)) || h.z<=0. || h.z>=1. {return 1.;}
    let size=vec2<i32>(textureDimensions(shadow));
    let coord=uv*vec2<f32>(size)-0.5;
    let corner=vec2<i32>(floor(coord));
    let bias = min(0.00012, 0.12 * length(vec3(f.shadow[0].z, f.shadow[1].z, f.shadow[2].z)));
    var sum=0.;
    for(var y=0;y<2;y++){for(var x=0;x<2;x++){
        let at=clamp(corner+vec2(x,y),vec2(0),size-1);
        let weights=mix(vec2(1.)-fract(coord),fract(coord),vec2<f32>(f32(x),f32(y)));
        sum+=weights.x*weights.y*select(0.,1.,h.z-bias<=textureLoad(shadow,at,0));
    }}
    return sum;
}
struct Air { @location(0) near:vec4<f32>, @location(1) far:vec4<f32> }
// Integrate transmittance and in-scattering to each depth. A near silhouette never
// inherits the background ray's longer path. The fractional last step is evaluated
// separately so the two endpoints share one shadow march.
@fragment fn march(@builtin(position) pos:vec4<f32>) -> Air {
    let size=vec2<f32>(textureDimensions(layers));
    let uv=pos.xy/ceil(size*.5);
    let lay=textureLoad(layers,min(vec2<i32>(uv*size),vec2<i32>(size)-1),0);
    let dir=normalize(relative(uv,0.01));
    let g=0.45;
    let k=max(1.+g*g-2.*g*dot(dir,f.sun.xyz),0.001);
    let phase=0.2+(1.-g*g)/(k*sqrt(k));
    let ends=min(lay.zw,vec2(160.));
    let count=u32(clamp(8.+ends.y*.1,8.,24.));
    var result=vec2(0.);
    var trans=vec2(1.);
    for(var i=0u;i<count;i++){
        let a=f32(i)/f32(count); let b=f32(i+1u)/f32(count);
        let lo=ends.y*mix(a*a,a,0.5); let hi=ends.y*mix(b*b,b,0.5);
        let p=dir*((lo+hi)*.5);
        let density=f.camera.w*(0.22+exp(-max(f.camera.x+p.y-67.,0.)/32.))*(1.+2.*f.camera.z);
        let step_t=exp(-density*clamp(ends-vec2(lo),vec2(0.),vec2(hi-lo)));
        let vis=visibility(p)*cloud_visibility(p);
        result+=trans*(1.-step_t)*vis;
        trans*=step_t;
    }
    var out:Air;
    // Open-air sunlight already contributes to the material haze. Remove its
    // unshadowed share before adding the directional shafts.
    let cut = mix(.35,.78,smoothstep(.35,.9,dot(dir,f.sun.xyz)));
    let optical = vec2(1.)-trans;
    let scatter = max(result-cut*optical, vec2(0.));
    let shade = clamp(optical-result,vec2(0.),vec2(1.));
    out.near=vec4(f.light.rgb*(phase*scatter.x),shade.x);
    out.far=vec4(f.light.rgb*(phase*scatter.y),shade.y);
    return out;
}
@fragment fn composite(@builtin(position) pos:vec4<f32>) -> @location(0) vec4<f32> {
    let px=vec2<i32>(pos.xy);
    let l=textureLoad(layers,px,0);
    let half_size=vec2<i32>(textureDimensions(near_air));
    let size=vec2<i32>(textureDimensions(layers));
    let h=pos.xy*vec2<f32>(half_size)/vec2<f32>(size)-0.5;
    var sum=vec4(0.); var weights=0.;
    for(var y=0;y<2;y++){for(var x=0;x<2;x++){
        let q=clamp(vec2<i32>(floor(h))+vec2(x,y),vec2(0),half_size-1);
        let tap=textureLoad(layers,min(vec2<i32>((vec2<f32>(q)+.5)*vec2<f32>(size)/vec2<f32>(half_size)),size-1),0);
        let n=textureLoad(near_air,q,0);let b=textureLoad(far_air,q,0);
        let bilinear=mix(vec2(1.)-fract(h),fract(h),vec2<f32>(f32(x),f32(y)));
        let w=max(bilinear.x*bilinear.y,0.0001);
        let match_near=abs(tap.z-l.z)<=abs(tap.w-l.z);
        let match_far=abs(tap.z-l.w)<=abs(tap.w-l.w);
        let wn=w*l.y/(1.+abs(select(tap.w,tap.z,match_near)-l.z));
        let wf=w*(1.-l.y)/(1.+abs(select(tap.w,tap.z,match_far)-l.w));
        sum+=select(b,n,match_near)*wn+select(b,n,match_far)*wf;weights+=wn+wf;
    }}
    let air=sum/max(weights,1e-8);
    return vec4(air.rgb*f.camera.y,clamp(air.a*f.camera.y,0.,1.));
}
