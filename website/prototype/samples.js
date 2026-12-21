// Original scripts. All timings and prices are fictional fixtures.
// Cost in USD at illustrative list prices for writing + speech for the opening.
const trace = {sentence: 3.3, ready: 4.2}
const request = "Tell me a story about two brothers who find a lunchbox train. It only runs when they disagree."
const samples = [
  {file:"orchard", writer:"Current writer", ready:4.8, writing:0.024, speech:0.018,
   text:'“All aboard!” squeaked a voice inside the lunchbox. Leo lifted the lid. A tiny green train sat between two apple slices. “That’s my train,” said Max. “No, it’s mine!” said Leo. The wheels turned once. The brothers looked at each other. “Let’s share it,” they said together. The train stopped. A very small conductor took off his hat. “Oh, dear,” he said. “You two are getting along.”'},
  {file:"pocket", writer:"New writer", ready:1.2, writing:0.013, speech:0.018,
   text:'The first time Max and Leo agreed on anything, they nearly fell off a bridge. Five minutes earlier, the brothers had found a train in their lunchbox. “It can’t possibly fly,” Max had said. “Of course it can,” said Leo. And up they went, past the kitchen window, over the school, and straight onto a bridge made of toast. “We’re in trouble,” whispered Max. “I agree,” said Leo. Big mistake.'}
]
