#pragma once
#include <cstdint>
#include <stdexcept>

// Reuses the exclusively opened audio control device. A capable kernel driver
// also requests OFF on close, covering a killed process that cannot run RAII.
template<class Device> class RfSourceGuard {
    Device& io;
    bool capable;
    static constexpr uint32_t magic = 0xADC10000u;
public:
    explicit RfSourceGuard(Device& d) : io(d), capable((io.read(31) & 0xffff0000u) == magic) {}
    bool supported() const { return capable; }
    void select(unsigned mode) {
        if (mode > 2) throw std::runtime_error("invalid RF source");
        if (!capable) {
            if (mode == 1) throw std::runtime_error("image has no ADC source control");
            return;
        }
        off();
        if (!mode) return;
        io.write(31, magic | mode);
        io.wait([&] {
            auto s = io.read(31);
            if (s & 0xc0u) throw std::runtime_error("RF source fault");
            return !(s & 0x20u) && (s & 15u) == (mode | (mode << 2));
        });
    }
    void off() {
        if (!capable) return;
        io.write(31, magic);
        io.wait([&] {
            auto s = io.read(31);
            return !(s & 0xafu);
        });
    }
    void check() {
        if (capable && (io.read(31) & 0xc0u))
            throw std::runtime_error("ADC source overflow/control fault");
    }
    ~RfSourceGuard() {
        try { off(); } catch (...) {}
    }
};
