// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <bit>
#include <cstdint>
#include <limits>

namespace framegen::time_math {

// Ordered timestamps can span more than INT64_MAX nanoseconds.
constexpr std::uint64_t distance(std::int64_t lower, std::int64_t upper) noexcept {
    return static_cast<std::uint64_t>(upper) - static_cast<std::uint64_t>(lower);
}

constexpr std::int64_t saturating_add(std::int64_t a, std::int64_t b) noexcept {
    constexpr auto low = std::numeric_limits<std::int64_t>::min();
    constexpr auto high = std::numeric_limits<std::int64_t>::max();
    if (b > 0 && a > high - b) return high;
    if (b < 0 && a < low - b) return low;
    return a + b;
}

// Round span * fraction to the nearest nanosecond, with half ties up.
// A binary32 fraction in (0,1) has at most 24 significant bits. Split
// the 88-bit product at bit 32 so each multiply and carry fits in uint64_t.
constexpr std::uint64_t fractional_offset(std::uint64_t span, float fraction) noexcept {
    static_assert(std::numeric_limits<float>::is_iec559 && std::numeric_limits<float>::digits == 24);
    if (!(fraction > 0.0F)) return 0;
    if (fraction >= 1.0F) return span;
    const auto bits = std::bit_cast<std::uint32_t>(fraction);
    const unsigned shift = 150u - (bits >> 23);
    if (shift > 88u) return 0; // Includes all subnormal fractions.
    const std::uint64_t significand = (bits & 0x7fffffu) | 0x800000u;
    const auto low = (span & 0xffffffffu) * significand;
    const auto high = (span >> 32) * significand;
    if (shift <= 32u) {
        return (high << (32u - shift)) + ((low + (std::uint64_t{1} << (shift - 1u))) >> shift);
    }
    const auto upper = high + (low >> 32);
    return (upper + (std::uint64_t{1} << (shift - 33u))) >> (shift - 32u);
}

constexpr std::int64_t interpolate(std::int64_t start, std::int64_t end, float fraction) noexcept {
    if (end <= start) return start;
    const auto offset = fractional_offset(distance(start, end), fraction);
    // Unsigned arithmetic covers intervals crossing zero. The exact result
    // lies in [start, end], so conversion back to signed recovers it.
    return static_cast<std::int64_t>(static_cast<std::uint64_t>(start) + offset);
}

} // namespace framegen::time_math
