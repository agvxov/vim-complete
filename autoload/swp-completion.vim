" --- Init:
if !exists('g:vim_complete_swp_started')
    let g:vim_complete_swp_started = 1

	let s:completion_channel = v:null

    let s:first_channel_fault = v:true

    let s:socket_path = '/tmp/completion-server-' . getpid() . '.sock'

    let tags_file = '/home/anon/stow/vim/.vim/pack/hitags/start/hitags/cache/vim.tags'
    let log_file  = expand('<sfile>:p:h:h') . '/debug/server.log'
    let srv_exe   = expand('<sfile>:p:h:h') . '/bin/swp-completion-server.tcl'
    let cmd = [
        \ srv_exe,
        \ string(getpid()),
        \ tags_file
        \ ]

    call job_start(cmd, {
        \ 'out_io':     'file',
        \ 'out_name':   log_file,
        \ 'err_io':     'file',
        \ 'err_name':   log_file,
        \ 'stoponexit': '',
        \ })
endif

" --- Client protocol
function! s:open_channel()
	if type(s:completion_channel) != v:t_channel || ch_status(s:completion_channel) !=# 'open'
        let s:completion_channel = ch_open('unix:' . s:socket_path, {"mode": "nl"})
        if ch_status(s:completion_channel) !=# 'open'
            if s:first_channel_fault
                throw "Failed to open completion server socket."
                let s:first_channel_fault = v:false
            else
                echoerr "Failed to open completion server socket."
                return 1
            endif
        endif
    endif
	return 0
endfunction

function! CompletionPush()
    if s:open_channel() | return | endif

    call ch_sendraw(s:completion_channel, "< \n")
endfunction

function! CompletionConfig(filter)
    if s:open_channel() | return | endif

    call ch_sendraw(s:completion_channel, '? ' . a:filter . "\n")
endfunction

function! CompletionPoll()
    if s:open_channel() | return | endif

	call ch_sendraw(s:completion_channel, "= \n")
	let response = ch_readraw(s:completion_channel)

	if response =~ '^> ' " Push
		let words = split(strpart(response, 2), ' ')
        return [0, words]
	elseif response =~ '^-' " Pass
        return [1, []]
	endif
endfunction

function! VimCompleteSwpStatus()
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

        if response =~ '^> '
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

command! VimCompleteSwpStatus call VimCompleteSwpStatus()

autocmd BufWritePost * call CompletionPush()
