describe("probe oom", function()
  it("allocates past the cgroup memory limit", function()
    local chunks = {}
    for i = 1, 4096 do
      chunks[i] = string.format("%08d", i) .. string.rep("x", 1024 * 1024)
    end
    print("allocated " .. #chunks .. " MiB")
  end)
end)