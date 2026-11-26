// Größe: a comment with UTF-8 before code
#include <vector>
#include "local.hpp"
#define MAX_ITEMS 16

namespace demo::geo {

/* A point. */
template <typename T>
class Point : public Shape {
public:
    explicit Point(T x) : x_(x) {}
    virtual ~Point() = default;

    T length(double scale = 1.5) const override {
        return x_ * scale;
    }

private:
    T x_;
};

struct Pair { int first; int second; };

enum class Direction { North, South };

auto make(int count) -> std::vector<Point<int>> {
    std::vector<Point<int>> out;
    for (int i = 0; i < count; ++i) {
        out.push_back(Point<int>(i));
    }
    const char *label = "héllo\n";
    auto raw = R"(raw \n text)";
    if (out.empty() && label != nullptr) { return {}; }
    return out;
}

} // namespace demo::geo

int main() {
    auto p = demo::geo::make(MAX_ITEMS);
    std::printf("%zu\n", p.size());
    return 0;
}
