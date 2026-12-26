-- The multi handle, its callbacks and the share.
--
-- These tests need no internet connection. A small server in the same process
-- answers the requests.

local curl = require "lcurl"
local socket = require "socket"

local RESPONSE = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"

-- curl.error(...) with the same category and number is equal
local function multi_error(code)
   return curl.error(curl.ERROR_MULTI, code)
end

-- A finalizer needs a full cycle, the objects it releases another one.
local function collect()
   for _ = 1, 4 do collectgarbage() end
end

describe("lcurl.multi", function()
   local server, url, clients

   before_each(function()
      server = assert(socket.bind("127.0.0.1", 0))
      server:settimeout(0)
      local _, port = server:getsockname()
      url = ("http://127.0.0.1:%d/"):format(port)
      clients = {}
   end)

   after_each(function()
      for client in pairs(clients) do client:close() end
      server:close()
      collect()
   end)

   -- Accepts connections and answers the requests received so far.
   local function serve()
      local client = server:accept()
      if client then
         client:settimeout(0)
         clients[client] = ""
      end
      for c, received in pairs(clients) do
         local data, _, part = c:receive(4096)
         received = received .. (data or part or "")
         if received:find("\r\n\r\n", 1, true) then
            c:send(RESPONSE)
            received = ""
         end
         clients[c] = received
      end
   end

   local function new_easy(options)
      local easy = curl.easy {
         url = url, proxy = "", timeout = 10,
         writefunction = function() end,
      }
      if options then easy:setopt(options) end
      return easy
   end

   -- Runs all transfers with perform.
   local function perform(multi)
      local deadline = socket.gettime() + 10
      while multi:perform() > 0 do
         assert(socket.gettime() < deadline, "timeout")
         multi:wait(5)
         serve()
      end
   end

   -- Counts the finished transfers and removes them.
   local function finished(multi)
      local n = 0
      while true do
         local easy, ok, err = multi:info_read(true)
         if easy == 0 then return n end
         assert(ok, err)
         n = n + 1
      end
   end

   describe("with socketfunction", function()
      -- An event loop with select. `handles` gets the first argument of all
      -- calls of the callback, false instead of nil.
      local function run(multi, handles, count)
         local watched = {}
         multi:setopt_timerfunction(function() end)
         multi:setopt_socketfunction(function(easy, fd, what)
            handles[#handles + 1] = easy or false
            watched[fd] = what ~= curl.POLL_REMOVE and {
               what = what,
               getfd = function() return fd end,
               dirty = function() return false end,
            } or nil
         end)

         local deadline = socket.gettime() + 10
         local n = 0
         multi:socket_action()
         while n < count do
            assert(socket.gettime() < deadline, "timeout")
            local r, w = {}, {}
            for _, s in pairs(watched) do
               if s.what ~= curl.POLL_OUT then r[#r + 1] = s end
               if s.what ~= curl.POLL_IN then w[#w + 1] = s end
            end
            if #r + #w > 0 then
               r, w = socket.select(r, w, 0.005)
            else
               socket.sleep(0.005)
            end
            for _, s in ipairs(r) do
               multi:socket_action(s.getfd(), curl.CSELECT_IN)
            end
            for _, s in ipairs(w) do
               multi:socket_action(s.getfd(), curl.CSELECT_OUT)
            end
            multi:socket_action()
            serve()
            n = n + finished(multi)
         end
      end

      it("closes connections", function()
         local multi, handles, known = curl.multi(), {}, {}
         for i = 1, 3 do
            local easy = new_easy { forbid_reuse = i ~= 1 }
            known[easy] = true
            multi:add_handle(easy)
         end
         run(multi, handles, 3)
         multi:close()

         assert.is_true(#handles >= 6)
         for _, easy in ipairs(handles) do
            -- libcurl closes connections with a handle of its own
            assert.is_true(easy == false or known[easy])
         end
      end)

      it("works with the cURL module", function()
         local cURL = require "cURL"
         local multi, handles = cURL.multi(), {}
         local easy = cURL.easy { url = url, proxy = "", timeout = 10,
                                  writefunction = function() end }
         multi:add_handle(easy)
         run(multi, handles, 1)
         multi:close()

         local n = 0
         for _, e in ipairs(handles) do
            assert.is_true(e == false or e == easy)
            if e then n = n + 1 end
         end
         assert.is_true(n >= 1)
      end)
   end)

   it("keeps a handle in the cURL module if remove is refused", function()
      local cURL = require "cURL"
      local multi, removed = cURL.multi(), nil
      local easy
      easy = cURL.easy {
         url = url, proxy = "", timeout = 10,
         writefunction = function()
            removed = pcall(multi.remove_handle, multi, easy)
         end,
      }
      multi:add_handle(easy)
      perform(multi:handle())
      assert.is_false(removed)
      assert.equal(easy, (multi:info_read(true)))
      multi:close()
      easy:close()
   end)

   it("can be closed after its coroutine is collected", function()
      for _, remove in ipairs { true, false } do
         local count = 0
         local multi = curl.multi {
            timerfunction = function() count = count + 1 end,
            socketfunction = function() count = count + 1 end,
         }
         local easy = new_easy()
         coroutine.wrap(function()
            multi:add_handle(easy)
            for _ = 1, 5 do
               multi:socket_action()
               socket.sleep(0.01)
            end
         end)()
         collect()
         assert.is_true(count > 0)
         if remove then multi:remove_handle(easy) end
         multi:close()
         easy:close()
      end
   end)

   it("keeps the easy handles during a transfer", function()
      local multi, received = curl.multi(), 0
      for _ = 1, 10 do
         multi:add_handle(new_easy {
            writefunction = function(data)
               received = received + #data
               collect()
            end,
         })
      end
      collect()
      perform(multi)
      assert.equal(10, finished(multi))
      assert.equal(50, received)
      multi:close()
   end)

   it("releases the easy handles", function()
      local alive = setmetatable({}, { __mode = "k" })
      local multi = curl.multi()
      for i = 1, 3 do
         local easy = new_easy()
         alive[easy] = true
         multi:add_handle(easy)
         if i == 1 then multi:remove_handle(easy) end
         if i == 2 then easy:close() end
      end
      collect()
      local n = 0
      for easy in pairs(alive) do n = n + 1 end
      assert.equal(1, n)
      multi:close()
      collect()
      assert.is_nil(next(alive))
   end)

   it("refuses calls after close", function()
      local multi, easy = curl.multi(), new_easy()
      multi:close()
      multi:close()
      local bad_handle = multi_error(curl.E_MULTI_BAD_HANDLE)
      for _, call in ipairs {
         function() multi:add_handle(easy) end,
         function() multi:perform() end,
         function() multi:socket_action() end,
         function() multi:setopt_timerfunction(print) end,
         function() multi:setopt_socketfunction(print) end,
      } do
         local ok, err = pcall(call)
         assert.is_false(ok)
         assert.equal(bad_handle, err)
      end
      easy:close()
   end)

   it("refuses to free handles inside of a callback", function()
      local multi, results = curl.multi(), {}
      local easy
      easy = new_easy {
         httpheader = { "X-Test: 1" },
         writefunction = function()
            results.close = { pcall(easy.close, easy) }
            results.multi = { pcall(multi.close, multi) }
            results.reset = { pcall(easy.reset, easy) }
         end,
      }
      multi:add_handle(easy)
      perform(multi)

      local recursive = multi_error(curl.E_MULTI_RECURSIVE_API_CALL)
      assert.same({ false, recursive }, results.close)
      assert.same({ false, recursive }, results.multi)
      assert.is_false(results.reset[1])
      assert.equal(1, finished(multi))
      assert.equal(easy, easy:reset())
      easy:close()
      multi:close()
   end)

   it("refuses to reset an added handle", function()
      local multi = curl.multi()
      local easy = new_easy { httpheader = { "X-Test: 1" } }
      multi:add_handle(easy)
      assert.has_error(function() easy:reset() end)
      perform(multi)
      assert.equal(1, finished(multi))
      multi:close()
      easy:close()
   end)
end)

describe("lcurl.easy", function()
   it("refuses to free itself inside of a callback", function()
      local name = os.tmpname()
      finally(function() os.remove(name) end)
      local file = assert(io.open(name, "wb"))
      file:write("hello")
      file:close()

      local easy, results = nil, {}
      easy = curl.easy {
         url = "file:///" .. name:gsub("\\", "/"):gsub("^/", ""),
         writefunction = function()
            for _, k in ipairs { "close", "reset", "perform" } do
               results[k] = { pcall(easy[k], easy) }
            end
         end,
      }
      assert.equal(easy, easy:perform())
      local err = curl.error(curl.ERROR_EASY, curl.E_RECURSIVE_API_CALL)
      for _, k in ipairs { "close", "reset", "perform" } do
         assert.same({ false, err }, results[k])
      end
      assert.equal(easy, easy:perform())
      easy:close()
   end)
end)

describe("lcurl.share", function()
   it("can be closed before the easy handle", function()
      local easy, share = curl.easy(), curl.share()
      easy:setopt_share(share)
      share:close()
      share:close()
      assert.has_error(function()
         share:setopt_share(curl.LOCK_DATA_COOKIE)
      end)
      easy:close()
      easy:close()
   end)

   it("stays with the easy handle after reset", function()
      local alive = setmetatable({}, { __mode = "k" })
      local easy = curl.easy()
      do
         local share = curl.share()
         alive[share] = true
         easy:setopt_share(share)
      end
      easy:reset()
      collect()
      assert.is_true(next(alive) ~= nil)
      easy:unsetopt_share()
      collect()
      assert.is_nil(next(alive))
      easy:close()
   end)
end)
