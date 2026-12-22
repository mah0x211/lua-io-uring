---
--- This script is used as a before_build hook for luarocks-build-hooks.
--- It checks whether the current platform is supported and expands glob
--- patterns in rockspec.build.modules[*].sources so the LuaRocks builtin
--- backend (which does not support wildcards natively) can compile them.
---
local rockspec = ...

local configh = require('configh')
local cc = os.getenv('CC') or
               (rockspec and rockspec.variables and rockspec.variables.CC)
local cfgh = configh(cc)
cfgh:output_status(true)
cfgh:set_feature('_GNU_SOURCE')
-- struct io_uring_getevents_arg was added in Linux 5.11, which is the oldest
-- version this module supports
local supported = cfgh:check_header('linux/io_uring.h') and
                      cfgh:check_type('linux/io_uring.h',
                                      'struct io_uring_getevents_arg') and
                      cfgh:check_decl('sys/syscall.h', '__NR_io_uring_setup')
assert(cfgh:flush('src/config.h'))

-- create symbolic link to src/ directory
local function create_symlink(srcdir)
    os.remove('./impl')
    local cmd = ('ln -sf %s impl'):format(srcdir)
    print('create symlink: ' .. cmd)
    assert(os.execute(cmd))
end
create_symlink(supported and 'src/' or 'nosup/')

-- expand glob patterns in modules['io.uring'].sources so the builtin backend
-- can compile them (LuaRocks builtin does not support wildcards natively)
if rockspec and rockspec.build and rockspec.build.modules then
    local module = rockspec.build.modules['io.uring']
    local sources = module and module.sources
    if type(sources) == 'string' then
        sources = {
            sources,
        }
    end
    if type(sources) == 'table' then
        local expanded = {}
        for _, src in ipairs(sources) do
            if src:find('[*?]') then
                local pipe = assert(io.popen('ls ' .. src))
                for file in pipe:lines() do
                    expanded[#expanded + 1] = file
                end
                pipe:close()
            else
                expanded[#expanded + 1] = src
            end
        end
        module.sources = expanded
    end
end
