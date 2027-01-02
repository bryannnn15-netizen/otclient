/*
* Copyright (c) 2010-2026 OTClient <https://github.com/edubart/otclient>
*
* Permission is hereby granted, free of charge, to any person obtaining a copy
* of this software and associated documentation files (the "Software"), to deal
* in the Software without restriction, including without limitation the rights
* to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
* copies of the Software, and to permit persons to whom the Software is
* furnished to do so, subject to the following conditions:
*
* The above copyright notice and this permission notice shall be included in
* all copies or substantial portions of the Software.
*
* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
* IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
* FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
* AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
* LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
* OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
* THE SOFTWARE.
*/

#include "packet_player.h"

#include "framework/core/clock.h"
#include "framework/core/eventdispatcher.h"

#include <algorithm>
#include <cmath>
#include <limits>

PacketPlayer::~PacketPlayer()
{
    if (m_event)
        m_event->cancel();
}

PacketPlayer::PacketPlayer(const std::string_view& file)
{
#ifdef ANDROID
    std::ifstream f(std::string("records/") + std::string(file));
#else
    std::ifstream f(std::filesystem::path("records") / file);
#endif
    if (!f.is_open())
        return;
    std::string type, packetHex;
    ticks_t time;
    while (f >> type >> time >> packetHex) {
        // Convert hex string to binary data manually
        std::string packetStr;
        for (size_t i = 0; i < packetHex.length(); i += 2) {
            std::string byteString = packetHex.substr(i, 2);
            char byte = (char)strtol(byteString.c_str(), nullptr, 16);
            packetStr.push_back(byte);
        }
        auto packet = std::make_shared<std::vector<uint8_t>>(packetStr.begin(), packetStr.end());
        if (type == "<") {
            m_input.push_back(std::make_pair(time, packet));
        } else if (type == ">") {
            m_output.push_back(std::make_pair(time, packet));
        }
    }
}

void PacketPlayer::start(std::function<void(std::shared_ptr<std::vector<uint8_t>>)> recvCallback,
                         std::function<void(std::error_code)> disconnectCallback)
{
    m_lastClock = g_clock.millis();
    m_playTime = 0;
    m_speed = 1.0;
    m_paused = false;
    m_recvCallback = recvCallback;
    m_disconnectCallback = disconnectCallback;
    scheduleProcess(50);
}

void PacketPlayer::advanceClock()
{
    const ticks_t now = g_clock.millis();
    if (!m_paused && now > m_lastClock)
        m_playTime += static_cast<double>(now - m_lastClock) * m_speed;
    m_lastClock = now;
}

void PacketPlayer::scheduleProcess(int delay)
{
    if (m_event)
        m_event->cancel();
    m_event = g_dispatcher.scheduleEvent(std::bind(&PacketPlayer::process, this), std::max(delay, 1));
}

int PacketPlayer::delayUntilNextPacket() const
{
    if (m_input.empty())
        return 0;

    const double remainingRecorded = static_cast<double>(m_input.front().first) - m_playTime;
    if (remainingRecorded <= 0.0)
        return 0;

    const double wallDelay = remainingRecorded / m_speed;
    if (wallDelay < 1.0)
        return 0;
    if (wallDelay >= static_cast<double>(std::numeric_limits<int>::max()))
        return std::numeric_limits<int>::max();
    return static_cast<int>(std::ceil(wallDelay));
}

void PacketPlayer::setPaused(const bool paused)
{
    if (paused == m_paused)
        return;

    advanceClock();
    m_paused = paused;
    if (m_paused) {
        if (m_event)
            m_event->cancel();
        m_event = nullptr;
        return;
    }

    if (m_recvCallback && !m_input.empty())
        scheduleProcess(1);
}

void PacketPlayer::setSpeed(double speed)
{
    if (!(speed > 0.0) || !std::isfinite(speed))
        speed = 1.0;
    speed = std::clamp(speed, 1.0, 4.0);
    if (speed == m_speed)
        return;

    advanceClock();
    m_speed = speed;
    if (!m_paused && m_recvCallback && !m_input.empty())
        scheduleProcess(1);
}

void PacketPlayer::stop()
{
    if (m_event)
        m_event->cancel();
    m_event = nullptr;
}

void PacketPlayer::onOutputPacket(const OutputMessagePtr& packet)
{
    if (packet->getBuffer()[0] == 0x14) { // logout
        m_disconnectCallback(asio::error::eof);
        stop();
    }
}

void PacketPlayer::process()
{
    m_event = nullptr;
    if (m_paused)
        return;

    advanceClock();

    while (!m_input.empty()) {
        if (delayUntilNextPacket() > 0)
            break;

        auto packet = m_input.front().second;
        m_input.pop_front();
        m_recvCallback(packet);
        if (m_paused || !m_recvCallback)
            return;
    }

    if (m_paused)
        return;

    if (!m_input.empty()) {
        scheduleProcess(delayUntilNextPacket());
        return;
    }

    if (m_disconnectCallback)
        m_disconnectCallback(asio::error::eof);
    stop();
}
