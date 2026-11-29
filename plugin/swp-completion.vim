if exists('g:loaded_swp_completion')
    finish
endif

let g:loaded_swp_completion = 1

call swp_completion#init()

command! VimCompleteSwpStatus call swp_completion#status()

augroup swp_completion
    autocmd!
    autocmd BufWritePost * call swp_completion#push()
augroup END
