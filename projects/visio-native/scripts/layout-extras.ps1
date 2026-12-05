﻿# Opt-in layout building blocks; dot-source native.ps1 before loading this file.
function Put-CableLegend {
    param(
        $Page,
        [string]$Name,
        [double]$X,
        [double]$Y,
        [string[]]$Kinds,
        [string]$Title = 'Cable Legend',
        [double]$Width = 2.6
    )
    $rowH = 0.24
    $height = 0.42 + ($Kinds.Count * $rowH)
    $bg = Put-Zone $Page ($Name + '-bg') ($X - $Width / 2) ($Y - $height / 2) ($X + $Width / 2) ($Y + $height / 2) 'RGB(250,252,254)'
    $null = Put-Text $Page ($Name + '-title') $X ($Y + $height / 2 - 0.18) ($Width - 0.16) 0.24 $Title 10 'RGB(25,25,25)' $true 0
    for ($i = 0; $i -lt $Kinds.Count; $i++) {
        $kind = $Kinds[$i]
        $ry = $Y + $height / 2 - 0.44 - ($i * $rowH)
        $color = Get-CableColor $kind
        $a = Put-Text $Page ($Name + "-p1-$i") ($X - $Width / 2 + 0.16) $ry 0.04 0.04 '' 6
        $b = Put-Text $Page ($Name + "-p2-$i") ($X - $Width / 2 + 0.72) $ry 0.04 0.04 '' 6
        $null = Put-Link $Page ($Name + "-line-$i") $a 0.5 0.5 $b 0.5 0.5 $color 1.4 $false
        $null = Put-Text $Page ($Name + "-lbl-$i") ($X + 0.34) $ry ($Width - 0.96) 0.2 $kind 9 'RGB(35,35,35)' $false 0
    }
    return $bg
}

function Put-FlowLegend {
    param(
        $Page,
        [string]$Name,
        [double]$X,
        [double]$Y,
        [string]$OutboundLabel = 'Outbound',
        [string]$ReturnLabel = 'Return',
        [string]$Title = 'Traffic Flow',
        [double]$Width = 2.6
    )
    $height = 0.92
    $bg = Put-Zone $Page ($Name + '-bg') ($X - $Width / 2) ($Y - $height / 2) ($X + $Width / 2) ($Y + $height / 2) 'RGB(252,250,247)'
    $null = Put-Text $Page ($Name + '-title') $X ($Y + $height / 2 - 0.18) ($Width - 0.16) 0.24 $Title 10 'RGB(25,25,25)' $true 0
    $rows = @(
        @{Tag='out'; Color='RGB(245,124,0)'; Label=$OutboundLabel; RY=($Y + 0.04)},
        @{Tag='ret'; Color='RGB(123,44,191)'; Label=$ReturnLabel; RY=($Y - 0.22)}
    )
    foreach ($item in $rows) {
        $ry = [double]$item.RY
        $t = $item.Tag
        $a = Put-Text $Page ($Name + "-p1-$t") ($X - $Width / 2 + 0.16) $ry 0.04 0.04 '' 6
        $b = Put-Text $Page ($Name + "-p2-$t") ($X - $Width / 2 + 0.72) $ry 0.04 0.04 '' 6
        $null = Put-FlowLink $Page ($Name + "-line-$t") $a 0.5 0.5 $b 0.5 0.5 $item.Color 1.6 13
        $null = Put-Text $Page ($Name + "-lbl-$t") ($X + 0.34) $ry ($Width - 0.96) 0.2 $item.Label 9 'RGB(35,35,35)' $false 0
    }
    return $bg
}

function Put-Table {
    param(
        $Page,
        [string]$Name,
        [double]$X,
        [double]$Y,
        [double[]]$ColWidths,
        [double]$RowHeight,
        [string[]]$Headers,
        [object[]]$Rows,
        [double]$FontSize = 9
    )
    $created = @()
    $allRows = [System.Collections.ArrayList]::new()
    $null = $allRows.Add($Headers)
    foreach ($row in $Rows) { $null = $allRows.Add($row) }
    for ($r = 0; $r -lt $allRows.Count; $r++) {
        $rowData = @($allRows[$r])
        $curX = $X
        $cy = $Y - ($r * $RowHeight) - ($RowHeight / 2)
        $isHeader = ($r -eq 0)
        for ($c = 0; $c -lt $ColWidths.Count; $c++) {
            $cw = [double]$ColWidths[$c]
            $cx = $curX + ($cw / 2)
            $cellName = if ($isHeader) { "$Name-h-$c" } else { "$Name-r$r-c$c" }
            $txt = if ($c -lt $rowData.Count -and $null -ne $rowData[$c]) { [string]$rowData[$c] } else { '' }
            $s = Put-Text $Page $cellName $cx $cy $cw $RowHeight $txt $FontSize 'RGB(25,25,25)' $isHeader 0
            Set-Cell $s 'LinePattern' '1'
            Set-Cell $s 'LineColor' 'RGB(170,180,190)'
            Set-Cell $s 'LineWeight' '0.5 pt'
            Set-Cell $s 'FillPattern' '1'
            Set-Cell $s 'FillForegnd' $(if ($isHeader) { 'RGB(230,238,248)' } else { 'RGB(255,255,255)' })
            $created += $s
            $curX += $cw
        }
    }
    return $created
}

function Put-StackBox {
    param(
        $Page,
        [string]$Name,
        [double]$X1,
        [double]$Y1,
        [double]$X2,
        [double]$Y2,
        [string]$Title
    )
    $box = Put-Zone $Page $Name $X1 $Y1 $X2 $Y2 'RGB(246,249,252)'
    Set-Cell $box 'LinePattern' '2'
    Set-Cell $box 'LineColor' 'RGB(90,120,150)'
    Set-Cell $box 'LineWeight' '0.9 pt'
    $null = Put-Text $Page ($Name + '-title') (($X1 + $X2) / 2) ($Y2 - 0.16) ([Math]::Max(0.8, $X2 - $X1 - 0.2)) 0.24 $Title 10 'RGB(45,70,95)' $true 0
    return $box
}

function Put-OrthoLink {
    param(
        $Page,
        [string]$Name,
        $From,
        $FX,
        $FY,
        $To,
        $TX,
        $TY,
        [string]$Color = 'RGB(80,100,120)',
        $Width = 1,
        [bool]$Dashed = $false
    )
    $s = Put-Link $Page $Name $From $FX $FY $To $TX $TY $Color $Width $Dashed
    Set-Cell $s 'ObjType' '2'
    Set-Cell $s 'ShapeRouteStyle' '1'
    Set-Cell $s 'ConLineRouteExt' '1'
    return $s
}
