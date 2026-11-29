" --- Init:
let s:plugin_root         = expand('<sfile>:p:h:h')
let s:socket_path         = '/tmp/completion-server-' . getpid() . '.sock'
let s:completion_channel  = get(s:, 'completion_channel', v:null)
let s:first_channel_fault = get(s:, 'first_channel_fault', v:true)
let s:server_job          = get(s:, 'server_job', v:null)

function! swp_completion#init()
    if type(s:server_job) == v:t_job && job_status(s:server_job) ==# 'run'
        return
    endif

    let l:tags_file = '/home/anon/stow/vim/.vim/pack/hitags/start/hitags/cache/vim.tags'
    let l:log_file  = s:plugin_root . '/debug/server.log'
    let l:srv_exe   = s:plugin_root . '/bin/swp-completion-server.tcl'
    let l:cmd = [
        \ l:srv_exe,
        \ string(getpid()),
        \ l:tags_file
        \ ]

    let s:server_job = job_start(l:cmd, {
        \ 'out_io':     'file',
        \ 'out_name':   l:log_file,
        \ 'err_io':     'file',
        \ 'err_name':   l:log_file,
        \ 'stoponexit': '',
        \ })
endfunction

" --- Client protocol
function! s:open_channel()
	if type(s:completion_channel) != v:t_channel || ch_status(s:completion_channel) !=# 'open'
        let s:completion_channel = ch_open('unix:' . s:socket_path, {"mode": "nl"})
        if ch_status(s:completion_channel) !=# 'open'
            if s:first_channel_fault
                let s:first_channel_fault = v:false
                throw "Failed to open completion server socket."
            else
                echoerr "Failed to open completion server socket."
                return 1
            endif
        endif
    endif
	return 0
endfunction

function! swp_completion#push()
    if s:open_channel() | return | endif

    call ch_sendraw(s:completion_channel, "< \n")
endfunction

function! swp_completion#config(filter)
    if s:open_channel() | return | endif

    call ch_sendraw(s:completion_channel, '? ' . a:filter . "\n")
endfunction

function! swp_completion#poll()
    if s:open_channel() | return [1, []] | endif

	call ch_sendraw(s:completion_channel, "= \n")
	let response = ch_readraw(s:completion_channel)

	if response =~ '^>' " Push
		let words = split(strpart(response, 2), ' ')
        return [0, words]
	elseif response =~ '^-' " Pass
        return [1, []]
	endif

    return [1, []]
endfunction

function! swp_completion#status()
    if getftype(s:socket_path) !=# 'socket'
        echohl WarningMsg
        echo "Vim-complete SWP daemon is not running: socket not found"
        echohl None
        return 0
    endif

    try
        if s:open_channel()
            throw "socket could not be opened"
        endif

        call ch_sendraw(s:completion_channel, "* \n")
        let response = ch_readraw(s:completion_channel, {'timeout': 500})

        if response =~ '^>'
            echo "Vim-complete SWP daemon is running and reachable"
            return 1
        endif

        echohl WarningMsg
        echo "Vim-complete SWP daemon is reachable but did not return a valid response"
        echohl None
        return 0
    catch
        echohl ErrorMsg
        echo "Vim-complete SWP daemon is not reachable: " . v:exception
        echohl None
        return 0
    endtry
endfunction
