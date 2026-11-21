        host_->onReverseCall([this](std::uint64_t callId, std::uint64_t nameId, const std::uint8_t* p, std::size_t n) { dispatchReverse_(callId, nameId, p, n); });
