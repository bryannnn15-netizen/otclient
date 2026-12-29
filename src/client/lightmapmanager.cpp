/*
 * Light-map support: companion WsT normal + emissive (_fx) atlases for map sprites.
 *
 * lightmaps.idx (little endian):
 *   char[4] 'SLMP'; u16 version=1; u16 cellSize=32; u16 atlasSize=2048;
 *   u16 normalAtlasCount; u16 fxAtlasCount; u16 reserved;
 *   u32 firstSpriteId; u32 lastSpriteId; u32 entryCount;
 *   entryCount * { u32 spriteId; u16 normalAtlas; u16 normalCell; u16 fxAtlas; u16 fxCell }
 *   cell = row * 64 + col; fxAtlas == 0xFFFF means no emission.
 */
#include "lightmapmanager.h"

#include "game.h"
#include "gameconfig.h"
#include "lightview.h"
#include "spritemanager.h"
#include "thingtype.h"

#include "framework/core/logger.h"
#include "framework/core/resourcemanager.h"
#include "framework/graphics/coordsbuffer.h"
#include "framework/graphics/drawpool.h"
#include "framework/graphics/drawpoolmanager.h"
#include "framework/graphics/framebuffer.h"
#include "framework/graphics/glutil.h"
#include "framework/graphics/image.h"
#include "framework/graphics/painter.h"
#include "framework/graphics/paintershaderprogram.h"
#include "framework/graphics/shader/shadersources.h"
#include "framework/graphics/texture.h"
#include "framework/graphics/textureatlas.h"

#include <algorithm>
#include <cstring>

LightMapManager g_lightMaps;

namespace {
constexpr uint16_t NONE = 0xFFFF;
constexpr int MAX_LIGHTS = 64;
constexpr int LIGHTMAP_CLIENT_VERSION = 772;

uint8_t pixelAlpha(const ImagePtr& image, const uint8_t* pixel)
{
    if (!image || !pixel)
        return 0;
    return image->getBpp() >= 4 ? pixel[3] : 255;
}

// Light positions are in map-framebuffer pixels (origin top-left, y down).
// Framebuffer textures are stored upside down, so v_TexCoord.y = 1 - y / height.
constexpr std::string_view lightFragmentShader = R"(
    varying mediump vec2 v_TexCoord;
    uniform sampler2D u_Tex0; // map colour (framebuffer)
    uniform sampler2D u_Tex1; // companion normals (framebuffer)
    uniform sampler2D u_Tex2; // companion emission (framebuffer)
    uniform lowp vec4 u_Color;
    uniform highp vec2 u_MapSize;
    uniform highp float u_TileSize;
    uniform lowp vec3 u_Ambient;
    uniform int u_LightCount;
    uniform highp vec4 u_Lights[64];      // x, y, intensity, unused
    uniform lowp vec3 u_LightColors[64];

    lowp vec4 calculatePixel() {
        lowp vec4 albedo = texture2D(u_Tex0, v_TexCoord);
        highp vec2 px = vec2(v_TexCoord.x * u_MapSize.x, (1.0 - v_TexCoord.y) * u_MapSize.y);

        lowp vec4 nsample = texture2D(u_Tex1, v_TexCoord);
        highp vec3 n = nsample.rgb * 2.0 - 1.0;
        n.y = -n.y; // stored normal Y points up, screen Y points down
        if (nsample.a < 0.01 || dot(n, n) < 0.01) n = vec3(0.0, 0.0, 1.0);
        n = normalize(n);

        // soft dusk/night sky light from the upper left, modulated by the normal
        highp vec3 sun = normalize(vec3(-0.45, -0.55, 0.70));
        highp float ambFactor = 0.62 + 0.38 * clamp(dot(n, sun), 0.0, 1.0) / max(sun.z, 0.001);
        lowp vec3 result = albedo.rgb * u_Ambient * ambFactor;

        for (int i = 0; i < 64; ++i) {
            if (i >= u_LightCount) break;
            highp vec4 lp = u_Lights[i];
            highp vec2 d = lp.xy - px;
            highp float dist = length(d);
            if (dist > lp.z * u_TileSize) continue;
            highp float atten = clamp((-dist / u_TileSize + lp.z) * 0.2, 0.0, 1.0);
            if (atten < 0.01) continue;
            highp vec3 L = normalize(vec3(d, 40.0));
            highp float ndl = clamp(dot(n, L), 0.0, 1.0);
            highp float shade = 0.30 + 0.70 * clamp(ndl / max(L.z, 0.001), 0.0, 1.8);
            lowp vec3 contrib = albedo.rgb * atten * shade * u_LightColors[i];
            result = result + contrib * (1.0 - clamp(result, 0.0, 1.0));
        }

        lowp float emis = texture2D(u_Tex2, v_TexCoord).r;
        lowp vec3 glow = vec3(1.0, 0.78, 0.42) * emis * 0.85;
        result = result + glow * (1.0 - clamp(result, 0.0, 1.0));

        return vec4(result, albedo.a) * u_Color;
    }
)";

constexpr std::string_view flatNormalFragmentShader = R"(
    varying mediump vec2 v_TexCoord;
    uniform sampler2D u_Tex0;
    lowp vec4 calculatePixel() {
        return vec4(0.5, 0.5, 1.0, texture2D(u_Tex0, v_TexCoord).a);
    }
)";

constexpr std::string_view flatFxFragmentShader = R"(
    varying mediump vec2 v_TexCoord;
    uniform sampler2D u_Tex0;
    lowp vec4 calculatePixel() {
        return vec4(0.0, 0.0, 0.0, texture2D(u_Tex0, v_TexCoord).a);
    }
)";

PainterShaderProgramPtr makeProgram(const std::string_view fragment)
{
    auto program = std::make_shared<PainterShaderProgram>();
    const std::string vertex = std::string(glslMainWithTexCoordsVertexShader) + std::string(glslPositionOnlyVertexShader);
    if (!program->addShaderFromSourceCode(ShaderType::VERTEX, vertex))
        return nullptr;
    const std::string frag = std::string(glslMainFragmentShader) + std::string(fragment);
    if (!program->addShaderFromSourceCode(ShaderType::FRAGMENT, frag))
        return nullptr;
    if (!program->link()) {
        g_logger.warning("Light maps: shader link failed: {}", program->log());
        return nullptr;
    }
    return program;
}
}

void LightMapManager::resetLoadedData()
{
    m_normalImages.clear();
    m_fxImages.clear();
    m_entries.clear();
    m_loaded = false;
}

bool LightMapManager::load(const std::string& dir)
{
    if (m_tried)
        return m_loaded;
    m_tried = true;
    resetLoadedData();

    std::string base = dir.empty() ? fmt::format("/data/things/{}/lightmaps/", LIGHTMAP_CLIENT_VERSION) : dir;
    if (base.empty())
        return false;
    if (base.back() != '/')
        base.push_back('/');

    const std::string idxPath = base + "lightmaps.idx";
    if (!g_resources.fileExists(idxPath)) {
        g_logger.info("Light maps: {} not found, light maps stay disabled", idxPath);
        return false;
    }

    try {
        const std::string data = g_resources.readFileContents(idxPath);
        if (data.size() < 28 || std::memcmp(data.data(), "SLMP", 4) != 0) {
            g_logger.warning("Light maps: invalid index {}", idxPath);
            return false;
        }
        const auto u16 = [&](const size_t o) { uint16_t v; std::memcpy(&v, data.data() + o, 2); return v; };
        const auto u32 = [&](const size_t o) { uint32_t v; std::memcpy(&v, data.data() + o, 4); return v; };
        const uint16_t version = u16(4);
        m_cellSize = u16(6);
        m_atlasSize = u16(8);
        const uint16_t normalCount = u16(10);
        const uint16_t fxCount = u16(12);
        m_firstSprite = u32(16);
        m_lastSprite = u32(20);
        const uint32_t count = u32(24);
        if (version != 1 || m_cellSize == 0 || m_atlasSize < m_cellSize || data.size() < 28 + static_cast<size_t>(count) * 12) {
            g_logger.warning("Light maps: unsupported or truncated index {}", idxPath);
            return false;
        }

        // Guard against a corrupt lastSpriteId that would allocate an enormous table.
        constexpr uint32_t MAX_SPRITE_ID = 1u << 24;
        if (m_lastSprite >= MAX_SPRITE_ID) {
            g_logger.warning("Light maps: last sprite id {} is out of range", m_lastSprite);
            return false;
        }

        // normalAtlas == NONE marks an unmapped sprite
        m_entries.assign(static_cast<size_t>(m_lastSprite) + 1, Entry{ NONE, 0, NONE, NONE });
        for (uint32_t i = 0; i < count; ++i) {
            const size_t o = 28 + static_cast<size_t>(i) * 12;
            const uint32_t sid = u32(o);
            if (sid >= m_entries.size())
                continue;
            Entry& e = m_entries[sid];
            e.normalAtlas = u16(o + 4);
            e.normalCell = u16(o + 6);
            e.fxAtlas = u16(o + 8);
            e.fxCell = u16(o + 10);
        }

        for (uint16_t i = 0; i < normalCount; ++i) {
            const auto img = Image::load(fmt::format("{}normal_{}.png", base, i));
            if (!img) {
                g_logger.warning("Light maps: missing {}normal_{}.png", base, i);
                resetLoadedData();
                return false;
            }
            m_normalImages.emplace_back(img);
        }
        for (uint16_t i = 0; i < fxCount; ++i) {
            const auto img = Image::load(fmt::format("{}fx_{}.png", base, i));
            if (!img) {
                g_logger.warning("Light maps: missing {}fx_{}.png", base, i);
                resetLoadedData();
                return false;
            }
            m_fxImages.emplace_back(img);
        }
        m_loaded = true;
        g_logger.info("Light maps: loaded {} mapped sprites from {}", count, base);
    } catch (const std::exception& e) {
        g_logger.warning("Light maps: failed to load: {}", e.what());
        resetLoadedData();
    }
    return m_loaded;
}

bool LightMapManager::loadDefault()
{
    if (!m_loaded)
        m_tried = false;
    return load();
}

void LightMapManager::terminate()
{
    m_recording.clear();
    m_frame = FrameData{};
    m_normalBuffer = nullptr;
    m_fxBuffer = nullptr;
    m_lightProgram = nullptr;
    m_flatNormalProgram = nullptr;
    m_flatFxProgram = nullptr;
    resetLoadedData();
    m_tried = false;
    m_frameActive = false;
    m_recordingActive = false;
    m_shaderTried = false;
    m_shaderOk = false;
}

void LightMapManager::setEnabled(const bool enabled)
{
    m_enabled = enabled;
    if (enabled && !m_tried)
        load();
    if (!m_enabled) {
        m_recordingActive = false;
        m_frameActive = false;
    }
}

bool LightMapManager::hasSprite(const uint32_t spriteId) const
{
    return m_loaded && spriteId < m_entries.size() && m_entries[spriteId].normalAtlas != NONE;
}

bool LightMapManager::ensureCompanion(ThingType* type, const int animationPhase)
{
    if (!type || type->m_category != ThingCategoryItem || g_game.isUsingProtobuf())
        return false;
    if (animationPhase < 0 || animationPhase >= static_cast<int>(type->m_textureData.size()))
        return false;

    auto& td = type->m_textureData[animationPhase];
    if (td.lightMapBuilt)
        return td.normalSource != nullptr;
    if (!td.source)
        return false;
    td.lightMapBuilt = true;

    const int spriteSize = std::max<int>(1, g_gameConfig.getSpriteSize());
    const int cellsPerRow = m_cellSize == 0 ? 0 : (m_atlasSize / m_cellSize);
    if (cellsPerRow <= 0)
        return false;

    int textureLayers = 1;
    const int numLayers = type->m_layers;
    const int indexSize = textureLayers * type->m_numPatternX * type->m_numPatternY * type->m_numPatternZ;
    const Size textureSize = td.source->getSize();
    const int framesPerRow = std::max(1, textureSize.width() / std::max(1, type->m_size.width() * spriteSize));

    auto normalImage = std::make_shared<Image>(textureSize);
    auto fxImage = std::make_shared<Image>(textureSize);
    bool any = false;

    for (int z = 0; z < type->m_numPatternZ; ++z) {
        for (int y = 0; y < type->m_numPatternY; ++y) {
            for (int x = 0; x < type->m_numPatternX; ++x) {
                for (int l = 0; l < numLayers; ++l) {
                    const int frameIndex = type->getTextureIndex(l % textureLayers, x, y, z);
                    if (frameIndex >= indexSize)
                        continue;
                    const Point framePos = Point((frameIndex % framesPerRow) * type->m_size.width(),
                                                 (frameIndex / framesPerRow) * type->m_size.height()) * spriteSize;

                    for (int h = 0; h < type->m_size.height(); ++h) {
                        for (int w = 0; w < type->m_size.width(); ++w) {
                            const uint32_t spriteIndex = type->getSpriteIndex(w, h, l, x, y, z, animationPhase);
                            if (spriteIndex >= type->m_spritesIndex.size())
                                continue;
                            const uint32_t spriteId = type->m_spritesIndex[spriteIndex];
                            if (spriteId == 0)
                                continue;
                            bool loading = false;
                            const auto& spriteImage = g_sprites.getSpriteImage(static_cast<int>(spriteId), loading);
                            if (loading) {
                                td.lightMapBuilt = false; // sprite file busy on another thread: retry next frame
                                return false;
                            }
                            if (!spriteImage)
                                continue;

                            const Point cellPos = framePos + Point(type->m_size.width() - w - 1, type->m_size.height() - h - 1) * spriteSize;
                            const bool mapped = hasSprite(spriteId);
                            const Entry* e = mapped ? &m_entries[spriteId] : nullptr;
                            if (mapped)
                                any = true;

                            const int cw = std::min<int>(spriteSize, spriteImage->getWidth());
                            const int ch = std::min<int>(spriteSize, spriteImage->getHeight());
                            for (int py = 0; py < ch; ++py) {
                                for (int px = 0; px < cw; ++px) {
                                    const uint8_t* sp = spriteImage->getPixel(px, py);
                                    if (pixelAlpha(spriteImage, sp) == 0)
                                        continue;
                                    const int dx = cellPos.x + px;
                                    const int dy = cellPos.y + py;
                                    if (dx < 0 || dy < 0 || dx >= textureSize.width() || dy >= textureSize.height())
                                        continue;

                                    uint8_t* np = normalImage->getPixel(dx, dy);
                                    uint8_t* fp = fxImage->getPixel(dx, dy);
                                    np[0] = 128; np[1] = 128; np[2] = 255; np[3] = 255;
                                    fp[0] = 0; fp[1] = 0; fp[2] = 0; fp[3] = 255;

                                    if (!e)
                                        continue;

                                    if (e->normalAtlas < m_normalImages.size()) {
                                        const auto& atlas = m_normalImages[e->normalAtlas];
                                        const int ax = (e->normalCell % cellsPerRow) * m_cellSize + px;
                                        const int ay = (e->normalCell / cellsPerRow) * m_cellSize + py;
                                        if (atlas && atlas->getBpp() >= 3 && ax < atlas->getWidth() && ay < atlas->getHeight()) {
                                            const uint8_t* src = atlas->getPixel(ax, ay);
                                            // black = outside the sprite in the companion: keep flat
                                            if (src[0] | src[1] | src[2]) {
                                                np[0] = src[0]; np[1] = src[1]; np[2] = src[2];
                                            }
                                        }
                                    }
                                    if (e->fxAtlas != NONE && e->fxAtlas < m_fxImages.size()) {
                                        const auto& atlas = m_fxImages[e->fxAtlas];
                                        const int ax = (e->fxCell % cellsPerRow) * m_cellSize + px;
                                        const int ay = (e->fxCell / cellsPerRow) * m_cellSize + py;
                                        if (atlas && atlas->getBpp() >= 1 && ax < atlas->getWidth() && ay < atlas->getHeight()) {
                                            const uint8_t v = atlas->getPixel(ax, ay)[0];
                                            fp[0] = v; fp[1] = v; fp[2] = v;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (!any)
        return false;

    td.normalSource = std::make_shared<Texture>(normalImage, false, false);
    td.normalSource->setSmooth(false);
    td.fxSource = std::make_shared<Texture>(fxImage, false, false);
    td.fxSource->setSmooth(false);
    return true;
}

void LightMapManager::beginMapFrame()
{
    m_recording.clear();
    m_recordingActive = false;
    if (!m_tried)
        load();
    if (!isEnabled())
        return;
    m_recordingActive = true;
}

void LightMapManager::recordThingDraw(ThingType* type, const int animationPhase, const Rect& screenRect, const Rect& textureRect, const TexturePtr& texture)
{
    if (!m_recordingActive || !texture || !screenRect.isValid() || !textureRect.isValid())
        return;

    CompanionDraw draw;
    draw.dest = screenRect;
    draw.src = textureRect;

    if (ensureCompanion(type, animationPhase)) {
        auto& td = type->m_textureData[animationPhase];
        draw.flat = false;
        draw.texture = td.normalSource;
        m_recording.push_back(draw);
        draw.texture = td.fxSource;
        draw.emission = true;
        m_recording.push_back(draw);
        return;
    }

    // unmapped thing (or creature/effect): overwrite with flat normal and zero emission
    draw.flat = true;
    draw.texture = texture;
    m_recording.push_back(draw);
}

void LightMapManager::endLightFrame(LightView* lightView)
{
    m_frameActive = false;
    if (!m_recordingActive || !lightView || !lightView->isDark())
        return;

    // copy: the map pool may skip its pre-draw on unchanged frames
    m_frame.draws = m_recording;
    m_frame.lights = lightView->getLightSources();
    m_frame.globalLight = lightView->getGlobalLightColor();
    m_frame.tileSize = static_cast<float>(std::max<uint16_t>(1, lightView->getTileSize()));
    const auto mapFb = g_drawPool.get(DrawPoolType::MAP)->getFrameBuffer();
    if (!mapFb || !mapFb->isValid())
        return;
    m_frame.mapSize = mapFb->getSize();
    if (m_frame.mapSize.isEmpty())
        return;
    m_frameActive = true;
}

bool LightMapManager::compileShaders()
{
    if (m_shaderTried)
        return m_shaderOk;
    m_shaderTried = true;
    m_lightProgram = makeProgram(lightFragmentShader);
    m_flatNormalProgram = makeProgram(flatNormalFragmentShader);
    m_flatFxProgram = makeProgram(flatFxFragmentShader);
    m_shaderOk = m_lightProgram && m_flatNormalProgram && m_flatFxProgram;
    if (!m_shaderOk)
        g_logger.warning("Light maps: shader compilation failed, using flat lighting");
    return m_shaderOk;
}

bool LightMapManager::ensureBuffers(const Size& size)
{
    if (size.isEmpty())
        return false;

    if (!m_normalBuffer) {
        m_normalBuffer = std::make_shared<FrameBuffer>();
        m_normalBuffer->setSmooth(false);
        m_fxBuffer = std::make_shared<FrameBuffer>();
        m_fxBuffer->setSmooth(false);
    }
    if (!m_normalBuffer->isValid() || m_normalBuffer->getSize() != size)
        m_normalBuffer->resize(size);
    if (!m_fxBuffer->isValid() || m_fxBuffer->getSize() != size)
        m_fxBuffer->resize(size);
    return m_normalBuffer->isValid() && m_fxBuffer->isValid();
}

bool LightMapManager::renderCompanions()
{
    if (!m_frameActive)
        return false;
    if (!compileShaders() || !ensureBuffers(m_frame.mapSize)) {
        m_frameActive = false;
        return false;
    }

    static CoordsBuffer coords;

    // normals
    m_normalBuffer->bind();
    g_painter->resetState();
    g_painter->resetClipRect();
    g_painter->setCompositionMode(CompositionMode::NORMAL);
    g_painter->resetTexture();
    g_painter->setColor(Color(128, 128, 255));
    coords.clear();
    coords.addRect(Rect(0, 0, m_frame.mapSize));
    g_painter->drawCoords(coords, DrawMode::TRIANGLE_STRIP);
    g_painter->setCompositionMode(CompositionMode::NORMAL);

    for (const auto& d : m_frame.draws) {
        if (d.emission || !d.texture)
            continue;
        coords.clear();
        Rect src = d.src;
        if (d.flat) {
            g_painter->setShaderProgram(m_flatNormalProgram.get());
            if (const auto* region = d.texture->getAtlasRegion(Fw::TextureAtlasType::MAP); region && region->isEnabled() && region->atlas) {
                src.translate(region->x, region->y);
                g_painter->setTexture(region->atlas->getId(), region->atlas->getTransformMatrixId());
            } else {
                d.texture->create();
                g_painter->setTexture(d.texture);
            }
        } else {
            g_painter->resetShaderProgram();
            d.texture->create();
            g_painter->setTexture(d.texture);
        }
        coords.addRect(d.dest, src);
        g_painter->setColor(Color::white);
        g_painter->drawCoords(coords, DrawMode::TRIANGLE_STRIP);
    }
    g_painter->resetShaderProgram();
    m_normalBuffer->release();

    // emission
    m_fxBuffer->bind();
    g_painter->resetState();
    g_painter->setCompositionMode(CompositionMode::NORMAL);
    g_painter->resetTexture();
    g_painter->setColor(Color(0, 0, 0));
    coords.clear();
    coords.addRect(Rect(0, 0, m_frame.mapSize));
    g_painter->drawCoords(coords, DrawMode::TRIANGLE_STRIP);
    g_painter->setCompositionMode(CompositionMode::NORMAL);

    for (const auto& d : m_frame.draws) {
        if ((!d.flat && !d.emission) || !d.texture)
            continue;
        coords.clear();
        Rect src = d.src;
        if (d.flat) {
            g_painter->setShaderProgram(m_flatFxProgram.get());
            if (const auto* region = d.texture->getAtlasRegion(Fw::TextureAtlasType::MAP); region && region->isEnabled() && region->atlas) {
                src.translate(region->x, region->y);
                g_painter->setTexture(region->atlas->getId(), region->atlas->getTransformMatrixId());
            } else {
                d.texture->create();
                g_painter->setTexture(d.texture);
            }
        } else {
            g_painter->resetShaderProgram();
            d.texture->create();
            g_painter->setTexture(d.texture);
        }
        coords.addRect(d.dest, src);
        g_painter->setColor(Color::white);
        g_painter->drawCoords(coords, DrawMode::TRIANGLE_STRIP);
    }
    g_painter->resetShaderProgram();
    m_fxBuffer->release();
    return true;
}

void LightMapManager::drawLit(const Rect& dest, const Rect& src, const FrameBufferPtr& mapFrameBuffer)
{
    if (!m_frameActive || !mapFrameBuffer || !m_normalBuffer || !m_fxBuffer)
        return;

    const auto& mapTex = mapFrameBuffer->getTexture();
    const auto& normalTex = m_normalBuffer->getTexture();
    const auto& fxTex = m_fxBuffer->getTexture();
    if (!mapTex || !normalTex || !fxTex || !m_lightProgram)
        return;

    mapTex->create();
    normalTex->create();
    fxTex->create();

    static CoordsBuffer coords;
    coords.clear();
    const Rect srcRect = src.isValid() ? src : Rect(0, 0, m_frame.mapSize);
    const Rect destRect = dest.isValid() ? dest : Rect(0, 0, m_frame.mapSize);
    coords.addRect(destRect, srcRect);

    g_painter->resetState();
    g_painter->setCompositionMode(CompositionMode::NORMAL);
    g_painter->setShaderProgram(m_lightProgram.get());
    g_painter->setTexture(mapTex);

    auto* prog = m_lightProgram.get();
    prog->bind();
    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D, normalTex->getId());
    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D, fxTex->getId());
    glActiveTexture(GL_TEXTURE0);

    prog->setUniformValue("u_MapSize", static_cast<float>(m_frame.mapSize.width()), static_cast<float>(m_frame.mapSize.height()));
    prog->setUniformValue("u_TileSize", m_frame.tileSize);
    prog->setUniformValue("u_Ambient", m_frame.globalLight.rF(), m_frame.globalLight.gF(), m_frame.globalLight.bF());

    const int count = std::min<int>(MAX_LIGHTS, static_cast<int>(m_frame.lights.size()));
    prog->setUniformValue("u_LightCount", count);
    float lights[MAX_LIGHTS * 4] = {};
    float colors[MAX_LIGHTS * 3] = {};
    for (int i = 0; i < count; ++i) {
        const auto& l = m_frame.lights[i];
        lights[i * 4 + 0] = static_cast<float>(l.pos.x);
        lights[i * 4 + 1] = static_cast<float>(l.pos.y);
        lights[i * 4 + 2] = static_cast<float>(l.intensity);
        const Color c = Color::from8bit(l.color);
        colors[i * 3 + 0] = c.rF();
        colors[i * 3 + 1] = c.gF();
        colors[i * 3 + 2] = c.bF();
    }
    glUniform4fv(glGetUniformLocation(prog->getProgramId(), "u_Lights"), MAX_LIGHTS, lights);
    glUniform3fv(glGetUniformLocation(prog->getProgramId(), "u_LightColors"), MAX_LIGHTS, colors);

    g_painter->drawCoords(coords, DrawMode::TRIANGLE_STRIP);

    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D, 0);
    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D, 0);
    glActiveTexture(GL_TEXTURE0);

    g_painter->resetShaderProgram();
    g_painter->resetCompositionMode();
}
