on run argv
    try
        set answer to display dialog (item 1 of argv) with title "Omni Core · Xác nhận tạo nhánh" buttons {"Hủy", "Tạo nhánh"} default button "Hủy" cancel button "Hủy" with icon caution giving up after 90
        if not (gave up of answer) and (button returned of answer is "Tạo nhánh") then return "create-local-branch"
    on error number -128
        return "cancel"
    end try
    return "cancel"
end run
