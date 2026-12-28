let first = "192.168.1.40"
let second = "192.168.1.41"
precondition(TVSelection.automaticIP(selectedIP: nil, foundIPs: []) == nil)
precondition(TVSelection.automaticIP(selectedIP: nil, foundIPs: [first]) == first)
precondition(TVSelection.automaticIP(selectedIP: nil, foundIPs: [first, second]) == nil)
precondition(TVSelection.automaticIP(selectedIP: second, foundIPs: [first]) == nil)
print("TVSelection: only a sole discovery result is selected; existing choices are preserved")
