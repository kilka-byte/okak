<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>title</key><string>EdgePanel</string>
<key>items</key><array>
<dict><key>cell</key><string>PSGroupCell</string><key>label</key><string>Панель</string></dict>
<dict>
<key>cell</key><string>PSSwitchCell</string>
<key>label</key><string>Включить панель</string>
<key>defaults</key><string>com.ilya.edgepanel</string>
<key>key</key><string>enabled</string>
<key>default</key><true/>
<key>PostNotification</key><string>com.ilya.edgepanel/prefschanged</string>
</dict>
<dict><key>cell</key><string>PSGroupCell</string><key>label</key><string>Оформление</string></dict>
<dict>
<key>cell</key><string>PSLinkListCell</string>
<key>detail</key><string>PSListItemsController</string>
<key>label</key><string>Тема</string>
<key>defaults</key><string>com.ilya.edgepanel</string>
<key>key</key><string>theme</string>
<key>default</key><integer>0</integer>
<key>validValues</key><array><integer>0</integer><integer>1</integer><integer>2</integer></array>
<key>validTitles</key><array><string>Системная</string><string>Светлая</string><string>Тёмная</string></array>
<key>PostNotification</key><string>com.ilya.edgepanel/prefschanged</string>
</dict>
<dict><key>cell</key><string>PSGroupCell</string><key>label</key><string>Полоска</string></dict>
<dict>
<key>cell</key><string>PSSliderCell</string>
<key>label</key><string>Высота</string>
<key>defaults</key><string>com.ilya.edgepanel</string>
<key>key</key><string>stripHeight</string>
<key>min</key><real>40</real>
<key>max</key><real>140</real>
<key>default</key><real>76</real>
<key>showValue</key><true/>
<key>PostNotification</key><string>com.ilya.edgepanel/prefschanged</string>
</dict>
<dict>
<key>cell</key><string>PSSliderCell</string>
<key>label</key><string>Толщина</string>
<key>defaults</key><string>com.ilya.edgepanel</string>
<key>key</key><string>stripWidth</string>
<key>min</key><real>4</real>
<key>max</key><real>14</real>
<key>default</key><real>6</real>
<key>showValue</key><true/>
<key>PostNotification</key><string>com.ilya.edgepanel/prefschanged</string>
</dict>
<dict>
<key>cell</key><string>PSSliderCell</string>
<key>label</key><string>Прозрачность</string>
<key>defaults</key><string>com.ilya.edgepanel</string>
<key>key</key><string>stripAlpha</string>
<key>min</key><real>0.2</real>
<key>max</key><real>1.0</real>
<key>default</key><real>0.75</real>
<key>showValue</key><true/>
<key>PostNotification</key><string>com.ilya.edgepanel/prefschanged</string>
</dict>
<dict><key>cell</key><string>PSGroupCell</string><key>label</key><string>Положение полоски</string></dict>
<dict>
<key>cell</key><string>PSButtonCell</string>
<key>label</key><string>Сбросить позицию полоски</string>
<key>action</key><string>resetPosition</string>
</dict>
</array></dict></plist>
