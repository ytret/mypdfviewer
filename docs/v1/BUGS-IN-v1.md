Bugs in v1

The bug order does not imply priority.

Tested on macOS only.

1. "The updated PDF could not be attached." error takes half the window height.
2. Compared to macOS Preview, during scrolling, the text appears bold/blurry
   first, and then normalizes, instead of appearing normal immediately.
   Confirmed in both Normal and Inverted modes. In Inverted mode it looks even
   blurrier because of the excessive text boldness reported in bug 6.
3. Changing the window width in "Fit width" mode makes the scroll position move
   down instead of staying the same.
4. Heisenbug - the top menu bar items are missing in some cases. I need to
   manually click on the document's tab item for them to appear, and it doesn't
   always help. Clicking inside the rendered document doesn't help.
5. The UI text is too small. I think it doesn't scale on an external 4K
   monitor?
6. In inverted mode, all text looks blurry and too bold. Maybe a limitation?
7. Window resize is clunky.
8. During fast scrolling in inverted mode, pages appear white for a moment.
9. Scrolling in the large ARM architecture manual feels clunky, and page text
   can disappear until scrolling stops.
