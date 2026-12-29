/*
 * Light-map support: companion WsT normal + emissive (_fx) atlases for map sprites.
 * Pack layout: data/things/<version>/lightmaps/lightmaps.idx + normal_N.png + fx_N.png
 */
#pragma once

#include "client/declarations.h"
#include "framework/graphics/declarations.h"
#include "framework/util/color.h"
#include "framework/util/point.h"
#include "framework/util/rect.h"
#include "framework/util/size.h"

#include <cstdint>
#include <string>
#include <vector>

struct LightMapLight
{
    Point pos;
    uint8_t intensity{ 0 };
    uint8_t color{ 215 };
};

class LightMapManager
{
public:
    // Loads data/things/<version>/lightmaps lazily. Returns false (and stays a no-op) if absent or invalid.
    bool load(const std::string& dir = "");
    bool loadDefault();
    void terminate();

    bool isLoaded() const { return m_loaded; }
    bool isEnabled() const { return m_enabled && m_loaded; }
    void setEnabled(bool enabled);
    bool hasSprite(uint32_t spriteId) const;

    // Called from MapView::drawFloor (map pre-draw) before tiles are drawn.
    void beginMapFrame();
    // Called from ThingType::draw for every textured thing drawn into the map pool.
    void recordThingDraw(ThingType* type, int animationPhase, const Rect& screenRect, const Rect& textureRect, const TexturePtr& texture);
    // Called from UIMap LIGHT pre-draw after drawLights(): snapshots recorded draws + lights for the render thread.
    void endLightFrame(LightView* lightView);

    // Called from LightView::draw (render thread) instead of the flat multiply when active.
    bool isFrameActive() const { return m_frameActive; }
    bool renderCompanions();
    void drawLit(const Rect& dest, const Rect& src, const FrameBufferPtr& mapFrameBuffer);

private:
    struct Entry
    {
        uint16_t normalAtlas{ 0 };
        uint16_t normalCell{ 0 };
        uint16_t fxAtlas{ 0xFFFF };
        uint16_t fxCell{ 0xFFFF };
    };

    struct CompanionDraw
    {
        Rect dest;
        Rect src;
        TexturePtr texture;       // colour texture (flat fallback) or companion texture
        bool flat{ true };
        bool emission{ false };   // flat=false: companion is the fx texture
    };

    struct FrameData
    {
        std::vector<CompanionDraw> draws;
        std::vector<LightMapLight> lights;
        Color globalLight{ Color::white };
        float tileSize{ 32.f };
        Size mapSize;
    };

    bool ensureCompanion(ThingType* type, int animationPhase);
    bool compileShaders();
    bool ensureBuffers(const Size& size);
    void resetLoadedData();

    bool m_tried{ false };
    bool m_loaded{ false };
    bool m_enabled{ true };
    bool m_frameActive{ false };
    bool m_shaderTried{ false };
    bool m_shaderOk{ false };

    uint16_t m_cellSize{ 32 };
    uint16_t m_atlasSize{ 2048 };
    std::vector<Entry> m_entries; // indexed by spriteId
    uint32_t m_firstSprite{ 0 };
    uint32_t m_lastSprite{ 0 };
    std::vector<ImagePtr> m_normalImages;
    std::vector<ImagePtr> m_fxImages;

    std::vector<CompanionDraw> m_recording;
    FrameData m_frame;
    bool m_recordingActive{ false };

    FrameBufferPtr m_normalBuffer;
    FrameBufferPtr m_fxBuffer;
    PainterShaderProgramPtr m_lightProgram;
    PainterShaderProgramPtr m_flatNormalProgram;
    PainterShaderProgramPtr m_flatFxProgram;
};

extern LightMapManager g_lightMaps;
