// macOS OpenGL.framework -> iOS OpenGLES.framework (ES 3.0) hardware bridge.
// Re-exports iOS OpenGLES.framework (~300 ES 3.0 entry points) while overriding:
//   - glBindFramebuffer(target, 0 -> defaultFBO)
//   - glGetIntegerv(GL_*_FRAMEBUFFER_BINDING -> 0 when bound to defaultFBO)
//   - glReadBuffer / glDrawBuffers / glDrawBuffer (GL_BACK -> GL_COLOR_ATTACHMENT0 on defaultFBO)
//   - glShaderSource (leaves #version 300 es / 100 untouched; adapts Desktop GLSL 110..330 -> 300 es)
//   - Desktop GL compat stubs (glClearDepth, glDepthRange, glPolygonMode, glBindFragDataLocation, CGL*)
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <stdio.h>
#import <time.h>

static CFBundleRef sOpenGLBundle = NULL;

__attribute__((constructor))
static void ShimRegisterOpenGLBundle(void) {
    if (CFBundleGetBundleWithIdentifier(CFSTR("com.apple.opengl")) != NULL) return;
    @autoreleasepool {
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ShimOpenGL.framework"];
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm fileExistsAtPath:dir]) {
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        }
        NSString *plistPath = [dir stringByAppendingPathComponent:@"Info.plist"];
        NSDictionary *info = @{
            @"CFBundleIdentifier": @"com.apple.opengl",
            @"CFBundleName": @"OpenGL",
            @"CFBundlePackageType": @"FMWK",
            @"CFBundleVersion": @"1.0",
        };
        [info writeToFile:plistPath atomically:YES];
        CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, (__bridge CFStringRef)dir, kCFURLPOSIXPathStyle, true);
        if (url) {
            sOpenGLBundle = CFBundleCreate(kCFAllocatorDefault, url);
            CFRelease(url);
        }
        CFBundleRef lookup = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.opengl"));
        NSLog(@"SHIM_GL registered synthetic com.apple.opengl bundle=%p (lookup=%p)", sOpenGLBundle, lookup);
    }
}

#define GL_EXPORT __attribute__((visibility("default")))

// Desktop GL constants not declared in ES3 headers
#ifndef GL_FRONT
#define GL_FRONT 0x0404
#endif
#ifndef GL_BACK
#define GL_BACK 0x0405
#endif
#ifndef GL_FRONT_LEFT
#define GL_FRONT_LEFT 0x0400
#endif
#ifndef GL_BACK_LEFT
#define GL_BACK_LEFT 0x0402
#endif
#ifndef GL_LEFT
#define GL_LEFT 0x0406
#endif

static void *ShimGLESHandle(void) {
    static void *h = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        h = dlopen("/System/Library/Frameworks/OpenGLES.framework/OpenGLES", RTLD_LAZY | RTLD_LOCAL);
    });
    return h;
}

static void *ShimGLESSym(const char *name) {
    void *h = ShimGLESHandle();
    return h ? dlsym(h, name) : NULL;
}

static unsigned int ShimQueryDefaultFBO(void) {
    static unsigned int (*fn)(void) = NULL;
    static int looked_up = 0;
    if (!looked_up) {
        fn = (unsigned int (*)(void))dlsym(RTLD_DEFAULT, "ShimGLGetDefaultFBO");
        looked_up = 1;
    }
    return fn ? fn() : 0u;
}

// MARK: Default FBO #0 -> CAEAGLLayer FBO #1 remapping

GL_EXPORT void glLinkProgram(GLuint program) {
    static void (*real_link)(GLuint) = NULL;
    static void (*real_getiv)(GLuint, GLenum, GLint *) = NULL;
    static void (*real_log)(GLuint, GLsizei, GLsizei *, GLchar *) = NULL;
    if (!real_link) real_link = (void (*)(GLuint))ShimGLESSym("glLinkProgram");
    if (!real_getiv) real_getiv = (void (*)(GLuint, GLenum, GLint *))ShimGLESSym("glGetProgramiv");
    if (!real_log) real_log = (void (*)(GLuint, GLsizei, GLsizei *, GLchar *))ShimGLESSym("glGetProgramInfoLog");
    if (!real_link) return;
    real_link(program);
    if (real_getiv && real_log) {
        GLint ok = 1;
        real_getiv(program, GL_LINK_STATUS, &ok);
        if (!ok) {
            char msg[1024] = {0};
            GLsizei len = 0;
            real_log(program, sizeof(msg) - 1, &len, msg);
            NSLog(@"SHIM_GL program %u link failed: %s", program, msg);
        }
    }
}

GL_EXPORT void glBindFramebuffer(GLenum target, GLuint framebuffer) {
    static void (*real_fn)(GLenum, GLuint) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLuint))ShimGLESSym("glBindFramebuffer");
    if (!real_fn) return;
    if (framebuffer == 0) {
        unsigned int def = ShimQueryDefaultFBO();
        if (def != 0) framebuffer = (GLuint)def;
    }
    real_fn(target, framebuffer);
}

GL_EXPORT void glBindFramebufferEXT(GLenum target, GLuint framebuffer) {
    glBindFramebuffer(target, framebuffer);
}

static BOOL ShimShouldExposeNativeGLES(void) {
    const char *env = getenv("SHIM_GL_EXPOSE_GLES");
    return (env && env[0] && env[0] != '0');
}

GL_EXPORT const GLubyte *glGetString(GLenum name) {
    static const GLubyte *(*real_fn)(GLenum) = NULL;
    if (!real_fn) real_fn = (const GLubyte *(*)(GLenum))ShimGLESSym("glGetString");
    if (!real_fn) return NULL;
    const GLubyte *s = real_fn(name);
    if (ShimShouldExposeNativeGLES()) {
        return s;
    }
    if (name == GL_VERSION && s && strncmp((const char *)s, "OpenGL ES 3", 11) == 0) {
        return (const GLubyte *)"3.3.0 (OpenGL ES 3.0 Apple Bridge)";
    }
    if (name == GL_SHADING_LANGUAGE_VERSION && s && strncmp((const char *)s, "OpenGL ES GLSL ES 3", 19) == 0) {
        return (const GLubyte *)"3.30 (OpenGL ES GLSL ES 3.00)";
    }
    return s;
}

GL_EXPORT void glGetIntegerv(GLenum pname, GLint *params) {
    static void (*real_fn)(GLenum, GLint *) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLint *))ShimGLESSym("glGetIntegerv");
    if (!real_fn || !params) return;
    BOOL nativeES = ShimShouldExposeNativeGLES();
    if (pname == 0x9126 /* GL_CONTEXT_PROFILE_MASK */) {
        *params = nativeES ? 4 /* GL_CONTEXT_ES2_PROFILE_BIT */ : 1 /* GL_CONTEXT_CORE_PROFILE_BIT */;
        return;
    }
    if (pname == 0x821E /* GL_CONTEXT_FLAGS */) {
        *params = 0;
        return;
    }
    real_fn(pname, params);
    if (!nativeES) {
        if (pname == GL_MAJOR_VERSION && *params == 3) {
            return;
        }
        if (pname == GL_MINOR_VERSION) {
            GLint maj = 0;
            real_fn(GL_MAJOR_VERSION, &maj);
            if (maj == 3 && *params < 3) *params = 3;
            return;
        }
    }
    if (pname == GL_FRAMEBUFFER_BINDING ||
        pname == GL_DRAW_FRAMEBUFFER_BINDING ||
        pname == GL_READ_FRAMEBUFFER_BINDING) {
        unsigned int def = ShimQueryDefaultFBO();
        if (def != 0 && (unsigned int)(*params) == def) {
            *params = 0;
        }
    }
}

static GLenum ShimRemapDefaultBufferEnum(GLenum buf, GLenum fboBindingQuery) {
    if (buf == GL_BACK || buf == GL_FRONT || buf == GL_BACK_LEFT || buf == GL_FRONT_LEFT || buf == GL_LEFT) {
        static void (*real_getiv)(GLenum, GLint *) = NULL;
        if (!real_getiv) real_getiv = (void (*)(GLenum, GLint *))ShimGLESSym("glGetIntegerv");
        GLint curFBO = 0;
        if (real_getiv) real_getiv(fboBindingQuery, &curFBO);
        unsigned int def = ShimQueryDefaultFBO();
        if (def != 0 && (unsigned int)curFBO == def) {
            return GL_COLOR_ATTACHMENT0;
        }
    }
    return buf;
}

GL_EXPORT void glReadBuffer(GLenum src) {
    static void (*real_fn)(GLenum) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum))ShimGLESSym("glReadBuffer");
    if (!real_fn) return;
    real_fn(ShimRemapDefaultBufferEnum(src, GL_READ_FRAMEBUFFER_BINDING));
}

GL_EXPORT void glDrawBuffers(GLsizei n, const GLenum *bufs) {
    static void (*real_fn)(GLsizei, const GLenum *) = NULL;
    if (!real_fn) real_fn = (void (*)(GLsizei, const GLenum *))ShimGLESSym("glDrawBuffers");
    if (!real_fn || n <= 0 || !bufs) return;
    if (n <= 16) {
        GLenum mapped[16];
        for (GLsizei i = 0; i < n; i++) {
            mapped[i] = ShimRemapDefaultBufferEnum(bufs[i], GL_DRAW_FRAMEBUFFER_BINDING);
        }
        real_fn(n, mapped);
    } else {
        real_fn(n, bufs);
    }
}

GL_EXPORT void glDrawBuffer(GLenum buf) {
    GLenum mapped = ShimRemapDefaultBufferEnum(buf, GL_DRAW_FRAMEBUFFER_BINDING);
    glDrawBuffers(1, &mapped);
}

// MARK: Desktop GL 3.2 BaseVertex & compat entry points over OpenGL ES 3.0

typedef struct {
    GLuint index;
    GLint vbo;
    GLint size;
    GLint type;
    GLint norm;
    GLint stride;
    GLint isInt;
    GLvoid *ptr;
} ShimSavedVertexAttrib;

static GLsizei ShimGLAttribTightStride(GLint size, GLenum type) {
    if (type == 0x8D9F /* GL_INT_2_10_10_10_REV */ || type == GL_UNSIGNED_INT_2_10_10_10_REV) {
        return 4;
    }
    GLsizei elem = 4;
    switch (type) {
        case GL_BYTE:
        case GL_UNSIGNED_BYTE:
            elem = 1;
            break;
        case GL_SHORT:
        case GL_UNSIGNED_SHORT:
        case GL_HALF_FLOAT:
            elem = 2;
            break;
        case GL_INT:
        case GL_UNSIGNED_INT:
        case GL_FLOAT:
        case GL_FIXED:
        default:
            elem = 4;
            break;
    }
    return (size > 0 ? size : 4) * elem;
}

static void ShimGLDrawElementsBaseVertexImpl(GLenum mode, GLsizei count, GLenum type,
                                             const void *indices, GLint basevertex,
                                             GLsizei instanceCount) {
    if (basevertex == 0) {
        if (instanceCount >= 0) {
            glDrawElementsInstanced(mode, count, type, indices, instanceCount);
        } else {
            glDrawElements(mode, count, type, indices);
        }
        return;
    }

    GLint maxAttribs = 16;
    glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maxAttribs);
    if (maxAttribs < 1) maxAttribs = 1;
    if (maxAttribs > 16) maxAttribs = 16;

    GLint prevVBO = 0;
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &prevVBO);

    ShimSavedVertexAttrib saved[16];
    int nSaved = 0;

    for (GLuint i = 0; i < (GLuint)maxAttribs; i++) {
        GLint enabled = 0;
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &enabled);
        if (!enabled) continue;
        GLint divisor = 0;
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_DIVISOR, &divisor);
        if (divisor != 0) continue;

        GLint vbo = 0, size = 4, vtype = GL_FLOAT, norm = GL_FALSE, stride = 0, isInt = 0;
        GLvoid *ptr = NULL;
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &vbo);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_SIZE, &size);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_TYPE, &vtype);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_NORMALIZED, &norm);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &stride);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_INTEGER, &isInt);
        glGetVertexAttribPointerv(i, GL_VERTEX_ATTRIB_ARRAY_POINTER, &ptr);

        ptrdiff_t effStride = (stride > 0) ? (ptrdiff_t)stride : (ptrdiff_t)ShimGLAttribTightStride(size, (GLenum)vtype);
        intptr_t shiftedAddr = (intptr_t)ptr + (intptr_t)basevertex * effStride;
        if (vbo != 0 && shiftedAddr < 0) continue;

        saved[nSaved++] = (ShimSavedVertexAttrib){
            .index = i, .vbo = vbo, .size = size, .type = vtype,
            .norm = norm, .stride = stride, .isInt = isInt, .ptr = ptr,
        };

        glBindBuffer(GL_ARRAY_BUFFER, (GLuint)vbo);
        if (isInt) {
            glVertexAttribIPointer(i, size, (GLenum)vtype, stride, (const void *)shiftedAddr);
        } else {
            glVertexAttribPointer(i, size, (GLenum)vtype, (GLboolean)norm, stride, (const void *)shiftedAddr);
        }
    }

    if (instanceCount >= 0) {
        glDrawElementsInstanced(mode, count, type, indices, instanceCount);
    } else {
        glDrawElements(mode, count, type, indices);
    }

    for (int k = 0; k < nSaved; k++) {
        glBindBuffer(GL_ARRAY_BUFFER, (GLuint)saved[k].vbo);
        if (saved[k].isInt) {
            glVertexAttribIPointer(saved[k].index, saved[k].size, (GLenum)saved[k].type,
                                   saved[k].stride, saved[k].ptr);
        } else {
            glVertexAttribPointer(saved[k].index, saved[k].size, (GLenum)saved[k].type,
                                  (GLboolean)saved[k].norm, saved[k].stride, saved[k].ptr);
        }
    }
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)prevVBO);
}

GL_EXPORT void glDrawElementsBaseVertex(GLenum mode, GLsizei count, GLenum type, const void *indices, GLint basevertex) {
    ShimGLDrawElementsBaseVertexImpl(mode, count, type, indices, basevertex, -1);
}

GL_EXPORT void glDrawRangeElementsBaseVertex(GLenum mode, GLuint start, GLuint end, GLsizei count, GLenum type, const void *indices, GLint basevertex) {
    (void)start;
    (void)end;
    ShimGLDrawElementsBaseVertexImpl(mode, count, type, indices, basevertex, -1);
}

GL_EXPORT void glDrawElementsInstancedBaseVertex(GLenum mode, GLsizei count, GLenum type, const void *indices, GLsizei instancecount, GLint basevertex) {
    ShimGLDrawElementsBaseVertexImpl(mode, count, type, indices, basevertex, instancecount);
}

GL_EXPORT void glMultiDrawElementsBaseVertex(GLenum mode, const GLsizei *count, GLenum type, const void *const *indices, GLsizei drawcount, const GLint *basevertex) {
    if (!count || !indices) return;
    for (GLsizei i = 0; i < drawcount; i++) {
        GLint bv = basevertex ? basevertex[i] : 0;
        ShimGLDrawElementsBaseVertexImpl(mode, count[i], type, indices[i], bv, -1);
    }
}

GL_EXPORT void glProvokingVertex(GLenum mode) { (void)mode; }
GL_EXPORT void glSampleMaski(GLuint maskNumber, GLbitfield mask) { (void)maskNumber; (void)mask; }

GL_EXPORT void glTexImage2DMultisample(GLenum target, GLsizei samples, GLenum internalformat,
                                       GLsizei width, GLsizei height, GLboolean fixedsamplelocations) {
    (void)target; (void)samples; (void)internalformat;
    (void)width; (void)height; (void)fixedsamplelocations;
}

GL_EXPORT void glTexImage3DMultisample(GLenum target, GLsizei samples, GLenum internalformat,
                                       GLsizei width, GLsizei height, GLsizei depth,
                                       GLboolean fixedsamplelocations) {
    (void)target; (void)samples; (void)internalformat;
    (void)width; (void)height; (void)depth; (void)fixedsamplelocations;
}

GL_EXPORT void glGetMultisamplefv(GLenum pname, GLuint index, GLfloat *val) {
    (void)pname; (void)index;
    if (val) {
        val[0] = 0.5f;
        val[1] = 0.5f;
    }
}

GL_EXPORT GLint glGetFragDataIndex(GLuint program, const GLchar *name) {
    (void)program; (void)name;
    return 0;
}

GL_EXPORT void glSamplerParameterIiv(GLuint sampler, GLenum pname, const GLint *params) {
    glSamplerParameteriv(sampler, pname, params);
}

GL_EXPORT void glSamplerParameterIuiv(GLuint sampler, GLenum pname, const GLuint *params) {
    glSamplerParameteriv(sampler, pname, (const GLint *)params);
}

typedef struct {
    GLuint id;
    uint64_t ns;
} ShimGLTimestampEntry;

static pthread_mutex_t gShimQueryLock = PTHREAD_MUTEX_INITIALIZER;
static ShimGLTimestampEntry gShimQueries[64];
static unsigned int gShimQueryCursor = 0;

GL_EXPORT void glQueryCounter(GLuint id, GLenum target) {
    (void)target;
    if (id == 0) return;
    uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    pthread_mutex_lock(&gShimQueryLock);
    int slot = -1;
    for (int i = 0; i < 64; i++) {
        if (gShimQueries[i].id == id) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        slot = (int)(gShimQueryCursor++ & 63u);
    }
    gShimQueries[slot].id = id;
    gShimQueries[slot].ns = nowNs;
    pthread_mutex_unlock(&gShimQueryLock);
}

static BOOL ShimGLFindTimestampQuery(GLuint id, uint64_t *outNs) {
    if (id == 0) return NO;
    BOOL found = NO;
    pthread_mutex_lock(&gShimQueryLock);
    for (int i = 0; i < 64; i++) {
        if (gShimQueries[i].id == id) {
            if (outNs) *outNs = gShimQueries[i].ns;
            found = YES;
            break;
        }
    }
    pthread_mutex_unlock(&gShimQueryLock);
    return found;
}

GL_EXPORT void glGetQueryObjectui64v(GLuint id, GLenum pname, GLuint64 *params) {
    if (!params) return;
    if (pname == GL_QUERY_RESULT_AVAILABLE) {
        *params = 1;
        return;
    }
    uint64_t tsNs = 0;
    if (pname == GL_QUERY_RESULT && ShimGLFindTimestampQuery(id, &tsNs)) {
        *params = tsNs;
        return;
    }
    GLuint v32 = 0;
    glGetQueryObjectuiv(id, pname, &v32);
    *params = (GLuint64)v32;
}

GL_EXPORT void glGetQueryObjecti64v(GLuint id, GLenum pname, GLint64 *params) {
    if (!params) return;
    GLuint64 v64 = 0;
    glGetQueryObjectui64v(id, pname, &v64);
    *params = (GLint64)v64;
}

// MARK: Desktop GLSL -> GLES3 header adapter (leaves #version 300 es / #version 100 untouched!)

GL_EXPORT void glShaderSource(GLuint shader, GLsizei count, const GLchar *const *string, const GLint *length) {
    static void (*real_fn)(GLuint, GLsizei, const GLchar *const *, const GLint *) = NULL;
    if (!real_fn) real_fn = (void (*)(GLuint, GLsizei, const GLchar *const *, const GLint *))ShimGLESSym("glShaderSource");
    if (!real_fn) return;
    if (count <= 0 || !string) {
        real_fn(shader, count, string, length);
        return;
    }

    // Concatenate into a single buffer to inspect #version header reliably
    size_t total = 0;
    for (GLsizei i = 0; i < count; i++) {
        if (!string[i]) continue;
        size_t len = (length && length[i] >= 0) ? (size_t)length[i] : strlen(string[i]);
        total += len;
    }
    if (total == 0) {
        real_fn(shader, count, string, length);
        return;
    }

    char *joined = (char *)malloc(total + 1);
    if (!joined) {
        real_fn(shader, count, string, length);
        return;
    }
    size_t off = 0;
    for (GLsizei i = 0; i < count; i++) {
        if (!string[i]) continue;
        size_t len = (length && length[i] >= 0) ? (size_t)length[i] : strlen(string[i]);
        memcpy(joined + off, string[i], len);
        off += len;
    }
    joined[off] = '\0';

    // Check first #version directive
    const char *verPos = strstr(joined, "#version");
    if (verPos) {
        const char *lineEnd = strchr(verPos, '\n');
        size_t lineLen = lineEnd ? (size_t)(lineEnd - verPos) : strlen(verPos);
        char lineBuf[128];
        if (lineLen >= sizeof(lineBuf)) lineLen = sizeof(lineBuf) - 1;
        memcpy(lineBuf, verPos, lineLen);
        lineBuf[lineLen] = '\0';

        // Already OpenGL ES shader (#version 300 es, #version 310 es, #version 100)? Leave untouched!
        if (strstr(lineBuf, " es") != NULL || strstr(lineBuf, "100") != NULL) {
            real_fn(shader, count, string, length);
            free(joined);
            return;
        }

        int verNum = 0;
        if (sscanf(lineBuf, "#version %d", &verNum) == 1 && verNum >= 110 && verNum <= 460) {
            const char *rest = lineEnd ? (lineEnd + 1) : "";
            const char *hdr = (verNum < 130) ? "#version 100\n" : "#version 300 es\n";
            BOOL hasGodotGLESMacro = (strstr(rest, "GLES_OVER_GL") != NULL);
            char precBuf[512];
            precBuf[0] = '\0';
            if (!hasGodotGLESMacro && strstr(rest, "precision ") == NULL) {
                snprintf(precBuf, sizeof(precBuf), "%s",
                         (verNum < 130)
                             ? "precision highp float;\nprecision highp int;\n"
                             : "precision highp float;\nprecision highp int;\nprecision highp sampler2D;\nprecision highp sampler3D;\nprecision highp samplerCube;\nprecision highp sampler2DArray;\nprecision highp sampler2DShadow;\n");
            } else if (verNum >= 130) {
                static const char *const kSamplerTypes[] = {
                    "sampler2D",
                    "sampler3D",
                    "samplerCube",
                    "sampler2DArray",
                    "sampler2DShadow",
                };
                size_t used = 0;
                for (size_t si = 0; si < sizeof(kSamplerTypes) / sizeof(kSamplerTypes[0]); si++) {
                    const char *stype = kSamplerTypes[si];
                    if (strstr(rest, stype) == NULL) continue;
                    char pHigh[48], pMed[48], pLow[48];
                    snprintf(pHigh, sizeof(pHigh), "precision highp %s;", stype);
                    snprintf(pMed, sizeof(pMed), "precision mediump %s;", stype);
                    snprintf(pLow, sizeof(pLow), "precision lowp %s;", stype);
                    if (strstr(rest, pHigh) == NULL &&
                        strstr(rest, pMed) == NULL &&
                        strstr(rest, pLow) == NULL) {
                        int n = snprintf(precBuf + used, sizeof(precBuf) - used,
                                         "precision highp %s;\n", stype);
                        if (n > 0 && used + (size_t)n < sizeof(precBuf)) {
                            used += (size_t)n;
                        }
                    }
                }
            }
            const char *prec = precBuf;
            size_t newLen = strlen(hdr) + strlen(prec) + strlen(rest);
            char *adapted = (char *)malloc(newLen + 1);
            if (adapted) {
                snprintf(adapted, newLen + 1, "%s%s%s", hdr, prec, rest);
                // Neutralize Godot's desktop GLES_OVER_GL / ARB extension directives so native GLES path activates
                static const char *const kDisableDirectives[] = {
                    "#define USE_GLES_OVER_GL",
                    "#define GLES_OVER_GL",
                    "#extension GL_ARB_shader_texture_lod",
                };
                for (size_t di = 0; di < sizeof(kDisableDirectives) / sizeof(kDisableDirectives[0]); di++) {
                    const char *pat = kDisableDirectives[di];
                    size_t plen = strlen(pat);
                    char *hit = adapted;
                    while ((hit = strstr(hit, pat)) != NULL) {
                        hit[0] = '/';
                        hit[1] = '/';
                        hit += plen;
                    }
                }
                // Strict GLSL ES rejects "#line 0" emitted by LÖVE's desktop wrapper
                char *p = adapted;
                while ((p = strstr(p, "#line 0")) != NULL) {
                    if (p[7] == '\n' || p[7] == '\r' || p[7] == ' ' || p[7] == '\0') {
                        p[6] = '1';
                    }
                    p += 7;
                }
                const GLchar *ptrs[1] = { adapted };
                GLint lens[1] = { (GLint)newLen };
                real_fn(shader, 1, ptrs, lens);
                free(adapted);
                free(joined);
                return;
            }
        }
    }

    real_fn(shader, count, string, length);
    free(joined);
}

GL_EXPORT void glCompileShader(GLuint shader) {
    static void (*real_compile)(GLuint) = NULL;
    static void (*real_getiv)(GLuint, GLenum, GLint *) = NULL;
    static void (*real_log)(GLuint, GLsizei, GLsizei *, GLchar *) = NULL;
    if (!real_compile) real_compile = (void (*)(GLuint))ShimGLESSym("glCompileShader");
    if (!real_getiv) real_getiv = (void (*)(GLuint, GLenum, GLint *))ShimGLESSym("glGetShaderiv");
    if (!real_log) real_log = (void (*)(GLuint, GLsizei, GLsizei *, GLchar *))ShimGLESSym("glGetShaderInfoLog");
    if (!real_compile) return;
    real_compile(shader);
    if (real_getiv && real_log) {
        GLint ok = 1;
        real_getiv(shader, GL_COMPILE_STATUS, &ok);
        if (!ok) {
            char msg[1024] = {0};
            GLsizei len = 0;
            real_log(shader, sizeof(msg) - 1, &len, msg);
            NSLog(@"SHIM_GL shader %u compile failed: %s", shader, msg);
        }
    }
}

// MARK: Desktop OpenGL compatibility wrappers missing in OpenGL ES 3.0

static void ShimNormalizeTexFormatForGLES3(GLint *ioInternalFormat, GLenum *ioFormat, GLenum *ioType, BOOL hasPixels) {
    GLint internalFormat = *ioInternalFormat;
    GLenum format = *ioFormat;
    GLenum type = *ioType;

    // Desktop packed 32-bit RGBA/BGRA types (little-endian arm64 byte order matches GL_UNSIGNED_BYTE)
    if (type == 0x8367 /* GL_UNSIGNED_INT_8_8_8_8_REV */ || type == 0x8035 /* GL_UNSIGNED_INT_8_8_8_8 */) {
        type = GL_UNSIGNED_BYTE;
    }
    // Apple OpenGLES BGRA_EXT requires internalFormat == GL_RGBA and type == GL_UNSIGNED_BYTE
    if (format == 0x80E1 /* GL_BGRA_EXT */) {
        internalFormat = GL_RGBA;
        type = GL_UNSIGNED_BYTE;
    } else if (internalFormat == 0x80E1 /* GL_BGRA_EXT */) {
        internalFormat = GL_RGBA;
    } else if (!hasPixels && (internalFormat == GL_RGB8 || (internalFormat == GL_RGB && type == GL_UNSIGNED_BYTE))) {
        // AppleMetalGLRenderer has no 3-channel RGB8 render target pixel format; upgrade FBO color attachments to RGBA8
        internalFormat = GL_RGBA8;
        format = GL_RGBA;
    } else if (!hasPixels && internalFormat == GL_SRGB8) {
        internalFormat = GL_SRGB8_ALPHA8;
        format = GL_RGBA;
    } else if (!hasPixels && (internalFormat == GL_RGBA32F || internalFormat == GL_RGB32F ||
                              (internalFormat == GL_RGBA && type == GL_FLOAT) ||
                              (internalFormat == GL_RGB && type == GL_FLOAT))) {
        // iOS OpenGLES 3.0 supports EXT_color_buffer_half_float (RGBA16F), NOT EXT_color_buffer_float (RGBA32F);
        // downgrade empty 32-bit float FBO color attachments (e.g. Godot 3 _render_target_allocate) to RGBA16F!
        internalFormat = GL_RGBA16F;
        format = GL_RGBA;
        type = GL_HALF_FLOAT;
    } else if (!hasPixels && (internalFormat == GL_RG32F || (internalFormat == GL_RG && type == GL_FLOAT))) {
        internalFormat = GL_RG16F;
        format = GL_RG;
        type = GL_HALF_FLOAT;
    } else if (!hasPixels && (internalFormat == GL_R32F || (internalFormat == GL_RED && type == GL_FLOAT))) {
        internalFormat = GL_R16F;
        format = GL_RED;
        type = GL_HALF_FLOAT;
    } else if (!hasPixels && (internalFormat == GL_RGB16F || internalFormat == 0x8054 /* GL_RGB16 */ ||
                              (internalFormat == GL_RGB && type == GL_HALF_FLOAT))) {
        internalFormat = GL_RGBA16F;
        format = GL_RGBA;
        type = GL_HALF_FLOAT;
    } else if (internalFormat == 0x822A /* Desktop GL_R16 */) {
        internalFormat = GL_R16F;
        if (!hasPixels) type = GL_HALF_FLOAT;
    } else if (internalFormat == 0x822C /* Desktop GL_RG16 */) {
        internalFormat = GL_RG16F;
        if (!hasPixels) type = GL_HALF_FLOAT;
    } else if (internalFormat == GL_RED) {
        internalFormat = (type == GL_FLOAT) ? GL_R32F : ((type == GL_HALF_FLOAT) ? GL_R16F : GL_R8);
    } else if (internalFormat == GL_RG) {
        internalFormat = (type == GL_FLOAT) ? GL_RG32F : ((type == GL_HALF_FLOAT) ? GL_RG16F : GL_RG8);
    } else if (internalFormat == GL_RGB && (type == GL_FLOAT || type == GL_HALF_FLOAT)) {
        internalFormat = (type == GL_FLOAT) ? GL_RGB32F : GL_RGB16F;
    } else if (internalFormat == GL_RGBA && (type == GL_FLOAT || type == GL_HALF_FLOAT)) {
        internalFormat = (type == GL_FLOAT) ? GL_RGBA32F : GL_RGBA16F;
    } else if (internalFormat == 0x805B /* Desktop GL_RGBA16 (used by Godot 3 GLES_OVER_GL 2D/HDR FBOs) */) {
        internalFormat = GL_RGBA16F;
        if (!hasPixels) type = GL_HALF_FLOAT;
    } else if (internalFormat == 0x8054 /* Desktop GL_RGB16 */) {
        internalFormat = GL_RGB16F;
    } else if (internalFormat == GL_DEPTH_COMPONENT) {
        internalFormat = (type == GL_FLOAT) ? GL_DEPTH_COMPONENT32F
                       : ((type == GL_UNSIGNED_SHORT) ? GL_DEPTH_COMPONENT16 : GL_DEPTH_COMPONENT24);
        if (!hasPixels && internalFormat == GL_DEPTH_COMPONENT24) type = GL_UNSIGNED_INT;
    } else if (internalFormat == 0x81A7 /* Desktop GL_DEPTH_COMPONENT32 */) {
        internalFormat = (type == GL_FLOAT) ? GL_DEPTH_COMPONENT32F : GL_DEPTH_COMPONENT24;
        if (!hasPixels && internalFormat == GL_DEPTH_COMPONENT24) type = GL_UNSIGNED_INT;
    }

    *ioInternalFormat = internalFormat;
    *ioFormat = format;
    *ioType = type;
}

GL_EXPORT void glTexImage2D(GLenum target, GLint level, GLint internalformat,
                            GLsizei width, GLsizei height, GLint border,
                            GLenum format, GLenum type, const void *pixels) {
    static void (*real_fn)(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *))ShimGLESSym("glTexImage2D");
    if (!real_fn) return;
    ShimNormalizeTexFormatForGLES3(&internalformat, &format, &type, pixels != NULL);
    real_fn(target, level, internalformat, width, height, 0, format, type, pixels);
}

GL_EXPORT void glTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset,
                               GLsizei width, GLsizei height, GLenum format, GLenum type, const void *pixels) {
    static void (*real_fn)(GLenum, GLint, GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, const void *) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLint, GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, const void *))ShimGLESSym("glTexSubImage2D");
    if (!real_fn) return;
    if (type == 0x8367 /* GL_UNSIGNED_INT_8_8_8_8_REV */ || type == 0x8035 /* GL_UNSIGNED_INT_8_8_8_8 */) {
        type = GL_UNSIGNED_BYTE;
    }
    real_fn(target, level, xoffset, yoffset, width, height, format, type, pixels);
}

static GLint ShimNormalizeTexParamValue(GLenum pname, GLint param) {
    if (pname == GL_TEXTURE_WRAP_S || pname == GL_TEXTURE_WRAP_T || pname == GL_TEXTURE_WRAP_R) {
        if (param == 0x2900 /* GL_CLAMP */ || param == 0x812D /* GL_CLAMP_TO_BORDER */) {
            return GL_CLAMP_TO_EDGE;
        }
    }
    return param;
}

GL_EXPORT void glTexParameteri(GLenum target, GLenum pname, GLint param) {
    static void (*real_fn)(GLenum, GLenum, GLint) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLenum, GLint))ShimGLESSym("glTexParameteri");
    if (!real_fn) return;
    if (pname == 0x1004 /* GL_TEXTURE_BORDER_COLOR */ || pname == 0x8501 /* GL_TEXTURE_LOD_BIAS */) return;
    real_fn(target, pname, ShimNormalizeTexParamValue(pname, param));
}

GL_EXPORT void glTexParameteriv(GLenum target, GLenum pname, const GLint *params) {
    static void (*real_iv)(GLenum, GLenum, const GLint *) = NULL;
    static void (*real_i)(GLenum, GLenum, GLint) = NULL;
    if (!real_iv) real_iv = (void (*)(GLenum, GLenum, const GLint *))ShimGLESSym("glTexParameteriv");
    if (!real_i) real_i = (void (*)(GLenum, GLenum, GLint))ShimGLESSym("glTexParameteri");
    if (!params) return;
    if (pname == 0x8E46 /* Desktop GL_TEXTURE_SWIZZLE_RGBA (used by Godot 3 GLES_OVER_GL fonts/icons) */) {
        if (real_i) {
            real_i(target, GL_TEXTURE_SWIZZLE_R, params[0]);
            real_i(target, GL_TEXTURE_SWIZZLE_G, params[1]);
            real_i(target, GL_TEXTURE_SWIZZLE_B, params[2]);
            real_i(target, GL_TEXTURE_SWIZZLE_A, params[3]);
        }
        return;
    }
    if (pname == 0x1004 /* GL_TEXTURE_BORDER_COLOR */ || pname == 0x8501 /* GL_TEXTURE_LOD_BIAS */) return;
    if (pname == GL_TEXTURE_WRAP_S || pname == GL_TEXTURE_WRAP_T || pname == GL_TEXTURE_WRAP_R) {
        GLint mapped = ShimNormalizeTexParamValue(pname, params[0]);
        if (real_i) real_i(target, pname, mapped);
        return;
    }
    if (real_iv) real_iv(target, pname, params);
}

GL_EXPORT void glTexParameterf(GLenum target, GLenum pname, GLfloat param) {
    static void (*real_fn)(GLenum, GLenum, GLfloat) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLenum, GLfloat))ShimGLESSym("glTexParameterf");
    if (!real_fn) return;
    if (pname == 0x1004 /* GL_TEXTURE_BORDER_COLOR */ || pname == 0x8501 /* GL_TEXTURE_LOD_BIAS */) return;
    if (pname == GL_TEXTURE_WRAP_S || pname == GL_TEXTURE_WRAP_T || pname == GL_TEXTURE_WRAP_R) {
        real_fn(target, pname, (GLfloat)ShimNormalizeTexParamValue(pname, (GLint)param));
        return;
    }
    real_fn(target, pname, param);
}

GL_EXPORT void glTexParameterfv(GLenum target, GLenum pname, const GLfloat *params) {
    static void (*real_fn)(GLenum, GLenum, const GLfloat *) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLenum, const GLfloat *))ShimGLESSym("glTexParameterfv");
    if (!real_fn || !params) return;
    if (pname == 0x1004 /* GL_TEXTURE_BORDER_COLOR */ || pname == 0x8501 /* GL_TEXTURE_LOD_BIAS */) return;
    real_fn(target, pname, params);
}

static BOOL ShimIsDesktopOnlyCap(GLenum cap) {
    return (cap == 0x884F /* GL_TEXTURE_CUBE_MAP_SEAMLESS */ ||
            cap == 0x8642 /* GL_PROGRAM_POINT_SIZE */ ||
            cap == 0x8DB9 /* GL_FRAMEBUFFER_SRGB */ ||
            cap == 0x809D /* GL_MULTISAMPLE */ ||
            cap == 0x0B20 /* GL_LINE_SMOOTH */ ||
            cap == 0x0DE1 /* GL_TEXTURE_2D fixed-function enable */);
}

GL_EXPORT void glEnable(GLenum cap) {
    static void (*real_fn)(GLenum) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum))ShimGLESSym("glEnable");
    if (!real_fn || ShimIsDesktopOnlyCap(cap)) return;
    real_fn(cap);
}

GL_EXPORT void glDisable(GLenum cap) {
    static void (*real_fn)(GLenum) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum))ShimGLESSym("glDisable");
    if (!real_fn || ShimIsDesktopOnlyCap(cap)) return;
    real_fn(cap);
}

GL_EXPORT GLenum glCheckFramebufferStatus(GLenum target) {
    static GLenum (*real_fn)(GLenum) = NULL;
    if (!real_fn) real_fn = (GLenum (*)(GLenum))ShimGLESSym("glCheckFramebufferStatus");
    if (!real_fn) return GL_FRAMEBUFFER_COMPLETE;
    GLenum st = real_fn(target);
    if (st != GL_FRAMEBUFFER_COMPLETE) {
        static int sIncompleteLogs = 0;
        if (sIncompleteLogs < 16) {
            sIncompleteLogs++;
            NSLog(@"SHIM_GL FBO incomplete target=0x%x status=0x%x", target, st);
        }
    }
    return st;
}

GL_EXPORT void glClearDepth(double depth) {
    static void (*real_fn)(GLfloat) = NULL;
    if (!real_fn) real_fn = (void (*)(GLfloat))ShimGLESSym("glClearDepthf");
    if (real_fn) real_fn((GLfloat)depth);
}

GL_EXPORT void glDepthRange(double nearVal, double farVal) {
    static void (*real_fn)(GLfloat, GLfloat) = NULL;
    if (!real_fn) real_fn = (void (*)(GLfloat, GLfloat))ShimGLESSym("glDepthRangef");
    if (real_fn) real_fn((GLfloat)nearVal, (GLfloat)farVal);
}

GL_EXPORT void glPolygonMode(GLenum face, GLenum mode) { (void)face; (void)mode; }
GL_EXPORT void glBindFragDataLocation(GLuint program, GLuint colorNumber, const GLchar *name) {
    (void)program; (void)colorNumber; (void)name;
}
GL_EXPORT void glBindFragDataLocationIndexed(GLuint program, GLuint colorNumber, GLuint index, const GLchar *name) {
    (void)program; (void)colorNumber; (void)index; (void)name;
}
GL_EXPORT void glFramebufferTexture(GLenum target, GLenum attachment, GLuint texture, GLint level) {
    static void (*real_fn)(GLenum, GLenum, GLenum, GLuint, GLint) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLenum, GLenum, GLuint, GLint))ShimGLESSym("glFramebufferTexture2D");
    if (real_fn) real_fn(target, attachment, GL_TEXTURE_2D, texture, level);
}
GL_EXPORT void glGetDoublev(GLenum pname, double *params) {
    if (!params) return;
    static void (*real_fn)(GLenum, GLfloat *) = NULL;
    if (!real_fn) real_fn = (void (*)(GLenum, GLfloat *))ShimGLESSym("glGetFloatv");
    GLfloat tmp[16] = {0};
    if (real_fn) real_fn(pname, tmp);
    params[0] = (double)tmp[0];
}

// MARK: macOS CGL (Core OpenGL) C API bridge

typedef int32_t CGLError;
typedef void *CGLContextObj;
typedef void *CGLPixelFormatObj;

GL_EXPORT CGLContextObj CGLGetCurrentContext(void) {
    static void *(*fn)(void) = NULL;
    if (!fn) fn = (void *(*)(void))dlsym(RTLD_DEFAULT, "ShimGLGetCurrentCGL");
    return fn ? fn() : NULL;
}

GL_EXPORT CGLError CGLSetCurrentContext(CGLContextObj ctx) {
    static int (*fn)(void *) = NULL;
    if (!fn) fn = (int (*)(void *))dlsym(RTLD_DEFAULT, "ShimGLMakeCurrentCGL");
    return fn ? (CGLError)fn(ctx) : 0;
}

GL_EXPORT CGLError CGLFlushDrawable(CGLContextObj ctx) {
    static int (*fn)(void *) = NULL;
    if (!fn) fn = (int (*)(void *))dlsym(RTLD_DEFAULT, "ShimGLFlushCurrent");
    return fn ? (CGLError)fn(ctx) : 0;
}

GL_EXPORT CGLError CGLChoosePixelFormat(const int32_t *attribs, CGLPixelFormatObj *pix, int32_t *npix) {
    (void)attribs;
    if (pix) *pix = (CGLPixelFormatObj)(uintptr_t)0xC610F001u;
    if (npix) *npix = 1;
    return 0;
}

GL_EXPORT CGLError CGLDestroyPixelFormat(CGLPixelFormatObj pix) { (void)pix; return 0; }
GL_EXPORT CGLError CGLReleasePixelFormat(CGLPixelFormatObj pix) { (void)pix; return 0; }
GL_EXPORT CGLPixelFormatObj CGLRetainPixelFormat(CGLPixelFormatObj pix) { return pix; }

GL_EXPORT CGLError CGLCreateContext(CGLPixelFormatObj pix, CGLContextObj share, CGLContextObj *ctx) {
    static void *(*fn)(void *, void *) = NULL;
    if (!fn) fn = (void *(*)(void *, void *))dlsym(RTLD_DEFAULT, "ShimGLCreateCGL");
    if (ctx) {
        void *created = fn ? fn(pix, share) : NULL;
        *ctx = created ? created : CGLGetCurrentContext();
    }
    return 0;
}

GL_EXPORT CGLError CGLDestroyContext(CGLContextObj ctx) {
    static void (*fn)(void *) = NULL;
    if (!fn) fn = (void (*)(void *))dlsym(RTLD_DEFAULT, "ShimGLReleaseCGL");
    if (fn && ctx) fn(ctx);
    return 0;
}
GL_EXPORT CGLError CGLReleaseContext(CGLContextObj ctx) {
    return CGLDestroyContext(ctx);
}
GL_EXPORT CGLContextObj CGLRetainContext(CGLContextObj ctx) {
    static void *(*fn)(void *) = NULL;
    if (!fn) fn = (void *(*)(void *))dlsym(RTLD_DEFAULT, "ShimGLRetainCGL");
    return (fn && ctx) ? fn(ctx) : ctx;
}
GL_EXPORT CGLError CGLUpdateContext(CGLContextObj ctx) { (void)ctx; return 0; }
GL_EXPORT CGLError CGLLockContext(CGLContextObj ctx) { (void)ctx; return 0; }
GL_EXPORT CGLError CGLUnlockContext(CGLContextObj ctx) { (void)ctx; return 0; }
GL_EXPORT CGLError CGLSetParameter(CGLContextObj ctx, int32_t pname, const int32_t *params) {
    (void)ctx; (void)pname; (void)params; return 0;
}
GL_EXPORT CGLError CGLGetParameter(CGLContextObj ctx, int32_t pname, int32_t *params) {
    (void)ctx; (void)pname;
    if (params) *params = 0;
    return 0;
}
GL_EXPORT CGLError CGLEnable(CGLContextObj ctx, int32_t pname) { (void)ctx; (void)pname; return 0; }
GL_EXPORT CGLError CGLDisable(CGLContextObj ctx, int32_t pname) { (void)ctx; (void)pname; return 0; }
GL_EXPORT CGLError CGLIsEnabled(CGLContextObj ctx, int32_t pname, int32_t *enable) {
    (void)ctx; (void)pname;
    if (enable) *enable = 0;
    return 0;
}
GL_EXPORT const char *CGLErrorString(CGLError error) {
    return error == 0 ? "no error" : "CGL error";
}
