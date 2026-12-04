#pragma once

#include <string>

namespace minfwm::sa {

struct LoadResult {
    bool ok = false;
    std::string message;
};

LoadResult installAndLoad(const std::string& targetUser = {});
LoadResult requestAdministratorLoad();
std::string defaultSocketPath(const std::string& user = {});

} // namespace minfwm::sa
